{-# LANGUAGE DataKinds #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedStrings #-}

-- Cuts etcd calls short, as a watch's ending cancels its quorum probe, and
-- checks that the next call on the same connection fails at once with an
-- ordinary gRPC error rather than hanging or rethrowing the cancellation, and
-- that a new connection works.
module Main (main) where

import Control.Exception (SomeAsyncException, SomeException, fromException, try)
import Control.Monad (forM_, void, when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Maybe (isJust)
import Data.ProtoLens.Labels ()
import IDR.Mesh.Etcd.Config (Server (Server))
import IDR.Mesh.Etcd.Connection (Timeouts (..), connect, unary)
import Network.GRPC.Common (GrpcError (GrpcUnavailable), GrpcException, Proxy (Proxy), grpcError)
import Network.GRPC.Common.Protobuf (Protobuf, defMessage, (&), (.~))
import Proto.API.Etcd qualified as P
import System.Environment (getArgs)
import System.Timeout (timeout)

main :: IO ()
main = do
  [url, user, passwordFile] <- getArgs
  let server = Server url user passwordFile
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
