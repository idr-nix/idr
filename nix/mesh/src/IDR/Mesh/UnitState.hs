{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.UnitState (UnitState (..), unitRunning, unitState) where

import Control.Monad (guard)
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Identity (lowerHex)
import System.Directory (doesFileExist)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))

-- A single systemd observation. Match the invocation before accepting any
-- readiness report, since a process can restart under the same unit name.
data UnitState = UnitState {unitActive :: BC.ByteString, unitRestarts :: Maybe Int, unitReload :: BC.ByteString, unitInvocation :: Maybe Text, unitIdle :: Bool, unitNetworkReady :: Bool}

unitRunning :: UnitState -> Bool
unitRunning unit = unitActive unit `elem` ["active", "reloading", "refreshing"]

unitState :: String -> IO (Maybe UnitState)
unitState name = do
  (code, out) <- readProcessBytes CloseStderr "systemctl" ["show", "--property=ActiveState,SubState,NRestarts,ReloadResult,InvocationID,Job", "--", name ++ ".service"]
  let fields = Map.fromList [(key, BC.drop 1 value) | line <- BC.lines out, let (key, value) = BC.break (== '=') line]
      field key = Map.lookup (BC.pack key) fields
  -- A oneshot that only provides a network has no process to fail
  -- when a required resource goes away.
  ready <- if field "SubState" == Just "exited" then doesFileExist ("/run/idr-network/ready" </> name) else pure True
  pure $ do
    guard (code == ExitSuccess)
    state <- field "ActiveState"
    guard (not (BC.null state))
    reload <- field "ReloadResult"
    let inv = do
          i <- T.pack . BC.unpack <$> field "InvocationID"
          guard (lowerHex 32 i)
          pure i
    pure (UnitState state (field "NRestarts" >>= fmap fst . BC.readInt) reload inv (state `elem` ["inactive", "failed"] && maybe True BC.null (field "Job")) ready)
