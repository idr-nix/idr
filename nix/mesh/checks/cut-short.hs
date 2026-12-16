{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedStrings #-}

-- Cuts etcd calls short, as a watch's ending cancels its quorum probe, and
-- checks that the next call on the same connection fails at once with an
-- ordinary gRPC error rather than hanging or rethrowing the cancellation, and
-- that a new connection works.
module Main (main) where

import Control.Concurrent (newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (AsyncCancelled (..), cancel, waitCatch, withAsync)
import Control.Exception (SomeAsyncException, SomeException, catch, fromException, try)
import Control.Monad (forM_, void, when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Maybe (isJust)
import Data.ProtoLens.Labels ()
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Etcd.Config (Server (Server))
import IDR.Mesh.Etcd.Connection (Timeouts (..), connect, unary, withAddressRefresh)
import Network.GRPC.Common (GrpcError (GrpcUnavailable), GrpcException, Proxy (Proxy), grpcError)
import Network.GRPC.Common.Protobuf (Protobuf, defMessage, (&), (.~))
import Proto.API.Etcd qualified as P
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Environment (getArgs)
import System.Timeout (timeout)

main :: IO ()
main =
  getArgs >>= \case
    ["--lookup-cancellation"] -> checkLookupCancellation
    [url, user, passwordFile] -> checkCalls url user passwordFile
    _ -> fail "Expected --lookup-cancellation or URL USER PASSWORD_FILE."

checkCalls :: String -> String -> FilePath -> IO ()
checkCalls url user passwordFile = do
  let server = Server url user passwordFile Nothing
      range client = void (unary client (Proxy @(Protobuf P.KV "range")) (defMessage & #key .~ "k"))
      unavailable err = fmap grpcError (fromException err :: Maybe GrpcException) == Just GrpcUnavailable
      cancellation err = isJust (fromException err :: Maybe SomeAsyncException)
  refused <- newIORef (0 :: Int)
  forM_ [1 .. 20 :: Int] $ \_ -> do
    closed <- timeout 20000000 . connect (Timeouts 5 5) Nothing server $ \client -> do
      range client
      -- A microsecond ends the call before its request is queued.
      first <- timeout 1 (range client)
      next <- timeout 2000000 (try (range client))
      case (first, next) of
        (_, Nothing) -> fail "A call hung after one was cut short."
        (_, Just (Right ())) -> pure ()
        (Nothing, Just (Left err))
          | unavailable err -> modifyIORef' refused (+ 1)
          | cancellation err -> fail ("A call after one cut short rethrew its cancellation: " ++ show (err :: SomeException))
        (_, Just (Left err)) -> fail ("A call failed: " ++ show err)
    when (null closed) $ fail "Closing a connection hung."
  count <- readIORef refused
  when (count == 0) $ fail "No call was cut short."
  putStrLn (show count ++ " of 20 connections refused calls after one was cut short.")

checkLookupCancellation :: IO ()
checkLookupCancellation = do
  entered <- newEmptyMVar
  cleaned <- newEmptyMVar
  let lookupAddresses =
        (putMVar entered () >> threadDelay 60000000)
          `catch` \AsyncCancelled -> putMVar cleaned () >> fail "lookup cleanup failed"
  withAddressRefresh lookupAddresses $ \_ -> takeMVar entered
  takeMVar cleaned

  -- The child stays alive after closing stdout. Cancellation must reap it.
  let child = "exec 1>&-; echo $$ > child.tmp; mv child.tmp child.pid; exec sleep 60"
      awaitChild = do
        seen <- doesFileExist "child.pid"
        if seen then readFile "child.pid" else threadDelay 1000 >> awaitChild
  withAsync (readProcessBytes CloseStderr "sh" ["-c", child]) $ \reader -> do
    pid <- takeWhile (/= '\n') <$> awaitChild
    cancel reader
    result <- waitCatch reader
    case result of
      Left err | Just AsyncCancelled <- fromException err -> pure ()
      _ -> fail "Cancelling the child lost the caller's exception."
    alive <- doesDirectoryExist ("/proc/" ++ pid)
    when alive $ fail "The cancelled child was not reaped."
