-- Once Valkey has loaded the snapshot of a clean stop, the snapshot goes:
-- after a crash, Valkey starts empty, not from an older one, which would
-- bring back old calls and dialogs. Valkey answers LOADING while it reads a
-- large one. This program is a package of its own and shares no module with
-- the others: Valkey restarts only when this file changes.
module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Database.Redis qualified as Redis
import System.Directory (removeFile)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Timeout (timeout)

main :: IO ()
main =
  getArgs >>= \arguments -> case arguments of
    [snapshot] -> do
      deadline <- (+ 110) <$> getPOSIXTime
      let wait = do
            answer <- timeout 2000000 (try (Redis.withConnect at (`Redis.runRedis` Redis.ping)))
            time <- getPOSIXTime
            case answer :: Maybe (Either SomeException (Either Redis.Reply Redis.Status)) of
              Just (Right (Right Redis.Pong)) -> removeFile snapshot `catchIOError` \failure -> if isDoesNotExistError failure then pure () else ioError failure
              _ | time >= deadline -> die "Valkey does not answer"
              _ -> threadDelay 250000 >> wait
      wait
    _ -> die "Usage: idr-sip-valkey-loaded SNAPSHOT"
  where
    at = Redis.defaultConnectInfo {Redis.connectHost = "127.0.0.1", Redis.connectPort = Redis.PortNumber 6379, Redis.connectTimeout = Just 2}
