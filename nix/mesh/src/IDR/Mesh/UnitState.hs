{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.UnitState (UnitState (..), unitRunning, unitState, unitStates, withUnitQueries) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.STM
import Control.Monad (forM_, forever, guard)
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Identity (lowerHex)
import System.Directory (doesFileExist)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO.Error (tryIOError)

-- A single systemd observation. Match the invocation before accepting any
-- readiness report, since a process can restart under the same unit name.
data UnitState = UnitState {unitActive :: BC.ByteString, unitRestarts :: Maybe Int, unitReload :: BC.ByteString, unitInvocation :: Maybe Text, unitIdle :: Bool, unitNetworkReady :: Bool}

unitRunning :: UnitState -> Bool
unitRunning unit = unitActive unit `elem` ["active", "reloading", "refreshing"]

unitState :: String -> IO (Maybe UnitState)
unitState name = Map.lookup name <$> unitStates [name]

-- Each request gets an observation made after it was submitted. Requests
-- arriving during systemctl wait for the next batch, even for the same unit.
withUnitQueries :: ((String -> IO (Maybe UnitState)) -> IO a) -> IO a
withUnitQueries use = do
  queue <- newTQueueIO
  let query name = do
        reply <- newEmptyTMVarIO
        atomically (writeTQueue queue (name, reply))
        atomically (takeTMVar reply)
      serve = forever $ do
        first <- atomically (readTQueue queue)
        threadDelay 50000
        requests <- (first :) <$> atomically (flushTQueue queue)
        result <- tryIOError (unitStates (map fst requests))
        let states = either (const Map.empty) id result
        atomically $ forM_ requests $ \(name, reply) ->
          putTMVar reply (Map.lookup name states)
  either id id <$> race serve (use query)

unitStates :: [String] -> IO (Map.Map String UnitState)
unitStates [] = pure Map.empty
unitStates names = do
  let args = ["show", "--property=Id,ActiveState,SubState,NRestarts,ReloadResult,InvocationID,Job", "--"]
  (code, out) <- readProcessBytes CloseStderr "systemctl" (args ++ map (++ ".service") names)
  if code /= ExitSuccess
    then pure Map.empty
    else Map.fromList . catMaybes <$> traverse parseUnit (blocks (BC.lines out))
  where
    blocks [] = []
    blocks rows = let (fields, rest) = break BC.null rows in fields : blocks (drop 1 rest)

parseUnit :: [BC.ByteString] -> IO (Maybe (String, UnitState))
parseUnit rows = do
  let fields = Map.fromList [(key, BC.drop 1 value) | line <- rows, let (key, value) = BC.break (== '=') line]
      field key = Map.lookup (BC.pack key) fields
  case field "Id" >>= BC.stripSuffix ".service" of
    Nothing -> pure Nothing
    Just raw -> do
      let name = BC.unpack raw
      -- A oneshot that only provides a network has no process to fail
      -- when a required resource goes away.
      ready <- if field "SubState" == Just "exited" then doesFileExist ("/run/idr-network/ready" </> name) else pure True
      pure $ do
        state <- field "ActiveState"
        guard (not (BC.null state))
        reload <- field "ReloadResult"
        let inv = do
              i <- T.pack . BC.unpack <$> field "InvocationID"
              guard (lowerHex 32 i)
              pure i
        pure (name, UnitState state (field "NRestarts" >>= fmap fst . BC.readInt) reload inv (state `elem` ["inactive", "failed"] && maybe True BC.null (field "Job")) ready)
