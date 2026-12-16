{-# LANGUAGE OverloadedStrings #-}

module Election (Election, campaign, held, declaredAt, superseded, again, retryWhile) where

import Control.Concurrent
import Control.Exception
import Control.Monad (void, when)
import Data.Aeson
import Data.ByteString.Char8 qualified as B
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (logLine)
import IDR.Common.Process
import Plan
import Report (Report, timed)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory)
import System.INotify (EventVariety (CloseWrite, Delete, MoveIn), addWatch, withINotify)

data Election = Election FilePath [String]

data Retry = Retry String deriving (Show)

instance Exception Retry where
  displayException (Retry reason) = reason

again :: String -> IO a
again = throwIO . Retry

-- A pending webhook or a CRD missing from discovery should not replay
-- earlier waves. Return to the election if another attempt took over. Most
-- waits, as for a CRD, are over within a fraction of a second.
retryWhile :: Report -> IO Bool -> IO a -> IO a
retryWhile report current action = loop 100000 ""
  where
    loop delay previous =
      action `catch` \(Retry reason) -> do
        when (previous /= reason) (logLine reason)
        timed report "retry_wait" (threadDelay delay)
        valid <- current
        if valid then loop (min 1000000 (delay * 2)) reason else again "Lost bootstrap ownership"

lease :: FilePath
lease = "/run/idr-mesh/leases/bootstrap.json"

held :: Election -> IO Bool
held (Election exe args) = do
  (code, _) <- readProcessBytes CloseStderr exe args
  current <- (>>= decodeStrict') <$> readOptionalFile lease
  now <- getPOSIXTime
  pure $
    code == ExitSuccess && case current of
      Just v | field v "version" == Number 1, field v "held" == Bool True, Number end <- field v "until" -> toRational end > toRational now
      _ -> False

-- Watch before observing. An active invocation campaigns until success or
-- failure, then exits so another candidate can verify the result.
campaign :: Report -> [String] -> (Election -> IO ()) -> IO ()
campaign report (exe : args) act = withINotify $ \watch -> do
  wake <- newEmptyMVar
  let election = Election exe args
      notify _ = void (tryPutMVar wake ())
      run previous = do
        leader <- timed report "election" (held election)
        if leader
          then
            act election `catch` \(Retry reason) -> do
              when (reason /= previous) (logLine reason)
              timed report "retry_wait" (threadDelay 1000000)
              run reason
          else timed report "election" (takeMVar wake) >> run previous
  _ <- addWatch watch [MoveIn, Delete, CloseWrite] (B.pack (takeDirectory lease)) notify
  run ""
campaign _ _ _ = fail "Missing mesh declaration check"

declaredAt :: Election -> IO Integer
declaredAt (Election exe args) = do
  (code, out) <- readProcessBytes CloseStderr exe (args ++ ["--json"])
  case decodeStrict' out of
    Just v | code == ExitSuccess, Success n <- fromJSON (field v "generation") -> pure n
    _ -> again "Bootstrap declaration is no longer current"

-- Whether the mesh is known to follow the declaration of another machine.
superseded :: [String] -> IO Bool
superseded [] = pure False
superseded (exe : args) = do
  (_, out) <- readProcessBytes CloseStderr exe (args ++ ["--json"])
  pure $ case decodeStrict' out of
    Just v -> field v "own" == Bool False && field v "generation" /= Null
    _ -> False
