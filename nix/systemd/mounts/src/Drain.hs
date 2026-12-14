{-# LANGUAGE DeriveAnyClass #-}

module Drain (preflight, verifyUnits) where

import Control.Monad (filterM, forM_, unless, when)
import Data.Aeson (FromJSON)
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import GHC.Generics (Generic)
import Mounts (Plan, each, saved, viewsChanged)
import System.Directory (canonicalizePath, doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import System.IO (readFile')
import System.Process (callProcess, readProcess)

data Processes = Managed | Workers | All deriving (Eq, Generic, FromJSON)

data Guard = Guard
  { fingerprint :: String,
    check :: [String],
    processes :: Processes
  }
  deriving (Generic, FromJSON)

type Inventory = Map String Guard

load :: FilePath -> IO Inventory
load path = canonicalizePath path >>= saved >>= maybe (fail ("Missing service inventory " ++ path)) pure

-- A delegated unit may put workers in subgroups. The service manager
-- retains ControlGroup while those processes exist, even with MainPID=0.
checkGroup :: String -> FilePath -> IO ()
checkGroup leader group = do
  pids <- words <$> readFile' (group </> "cgroup.procs")
  case filter (/= leader) pids of
    child : _ -> fail ("Drain surviving processes before switching. PID " ++ child ++ " remains in " ++ group)
    [] -> do
      -- A threaded domain lists all its processes here. Its threaded
      -- children have no readable cgroup.procs of their own.
      kind <- words <$> readFile' (group </> "cgroup.type")
      unless (kind == ["domain", "threaded"]) $ do
        children <- map (group </>) <$> listDirectory group
        filterM doesDirectoryExist children >>= mapM_ (checkGroup leader)

verify :: String -> Guard -> IO ()
verify unit guard = do
  info <- lines <$> readProcess "systemctl" ["show", "--property=ActiveState,MainPID,ControlGroup", unit] ""
  let field name = case [value | line <- info, Just value <- [stripPrefix (name ++ "=") line]] of
        [value] -> pure value
        _ -> fail ("Cannot determine " ++ name)
  state <- field "ActiveState"
  unless (state `elem` ["active", "failed", "inactive"]) (fail ("Service is " ++ state ++ ". Retry when it settles."))
  case guard.check of
    command : args | state == "active" -> callProcess command args
    _ -> pure ()
  when (guard.processes /= Managed) $ do
    leader <- field "MainPID"
    when (guard.processes == All && leader /= "0") $
      fail "Stop the main process before switching. KillMode=none leaves it running."
    group <- field "ControlGroup"
    case group of
      '/' : path | not (null path) -> checkGroup leader ("/sys/fs/cgroup" </> path)
      "" | leader == "0" -> pure ()
      _ -> fail "Cannot identify the service cgroup"

-- Always run the outgoing command against the outgoing service. A new
-- generation may change its control socket or omit the unit entirely.
preflight :: FilePath -> FilePath -> Plan -> IO ()
preflight previous incoming mounts = do
  old <- load previous
  new <- load incoming
  each (M.keys old) $ \unit -> forM_ (M.lookup unit old) $ \guard -> do
    let changed = (fingerprint <$> M.lookup unit new) /= Just guard.fingerprint
    disruptive <- if changed then pure True else viewsChanged mounts unit
    when disruptive (verify unit guard)

verifyUnits :: FilePath -> [String] -> IO ()
verifyUnits path units = do
  inventory <- load path
  each units $ \unit -> forM_ (M.lookup unit inventory) (verify unit)
