module Main (main) where

import Control.Concurrent.Async (race_)
import Control.Monad (unless)
import Controller (heartbeat, run)
import Data.Aeson (eitherDecodeFileStrict')
import Data.Time (diffUTCTime, getCurrentTime)
import Deployment (await)
import Election (whileHeld)
import IDR.Common.File (optionalFile)
import IDR.Kubernetes.Client (newClient)
import Settings (Settings (..))
import System.Directory (getModificationTime)
import System.Environment (getArgs)
import System.Exit (exitFailure)

main :: IO ()
main =
  getArgs >>= \args -> case args of
    ["run", path] -> do
      settings <- load path
      client <- newClient (api settings)
      race_ (heartbeat settings client) (whileHeld (run settings client))
    ["deployment", path] -> do
      settings <- load path
      newClient (api settings) >>= await settings
    -- The mesh's readiness probe, also of replicas that wait for the lease.
    ["ready", path] -> do
      written <- optionalFile (getModificationTime path) >>= maybe exitFailure pure
      now <- getCurrentTime
      unless (diffUTCTime now written < 45) exitFailure
    _ -> fail "Expected run, deployment or ready"
  where
    load path = eitherDecodeFileStrict' path >>= either fail pure
