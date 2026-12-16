-- Counters of the requests and the volumes that wait for a Pod's IDs. A file
-- in the state directory holds them for the machine's collector.
module Metrics (Metrics, new, observed, released, report, outdatedVolume, outdatedVolumes) where

import Control.Concurrent.STM
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, write)

data Metrics = Metrics
  { operations :: TVar (Map (Text, Text) (Integer, Double)),
    releases :: TVar Integer,
    written :: TVar BC.ByteString
  }

new :: IO Metrics
new = Metrics <$> newTVarIO M.empty <*> newTVarIO 0 <*> newTVarIO ""

-- Runs a request and counts it under the outcome that it returns.
observed :: Metrics -> Text -> (a -> Text) -> IO a -> IO a
observed metrics operation outcome action = do
  began <- getMonotonicTime
  result <- action
  ended <- getMonotonicTime
  atomically . modifyTVar' metrics.operations $
    M.insertWith (\(a, b) (c, d) -> (a + c, b + d)) (operation, outcome result) (1, ended - began)
  pure result

released :: Metrics -> IO ()
released metrics = atomically (modifyTVar' metrics.releases (+ 1))

-- Staged and published volumes, the PersistentVolumes of the staged ones
-- whose Secret holds other credentials now, and since when each waiting one
-- waits.
report :: Metrics -> FilePath -> Int -> Int -> [Text] -> [Integer] -> IO ()
report metrics path staged published outdated waiting = do
  counts <- readTVarIO metrics.operations
  gone <- readTVarIO metrics.releases
  let sample name labels value = name ++ (if null labels then "" else "{" ++ labels ++ "}") ++ " " ++ value
      named (operation, result) = "operation=\"" ++ T.unpack operation ++ "\",result=\"" ++ T.unpack result ++ "\""
      content =
        BC.pack . unlines $
          "# TYPE idr_csi_operations_total counter"
            : [sample "idr_csi_operations_total" (named k) (show n) | (k, (n, _)) <- M.toList counts]
            ++ "# TYPE idr_csi_operation_seconds_total counter"
            : [sample "idr_csi_operation_seconds_total" (named k) (show s) | (k, (_, s)) <- M.toList counts]
            ++ ["# TYPE idr_csi_released_volumes_total counter", sample "idr_csi_released_volumes_total" "" (show gone), "# TYPE idr_csi_volumes gauge"]
            ++ [sample "idr_csi_volumes" ("state=\"" ++ state ++ "\"") (show n) | (state, n) <- [("staged", staged), ("published", published), ("waiting", length waiting)]]
            ++ outdatedVolumes outdated
            ++ concat [["# TYPE idr_csi_waiting_since_seconds gauge", sample "idr_csi_waiting_since_seconds" "" (show (minimum waiting))] | not (null waiting)]
  before <- readTVarIO metrics.written
  if content == before
    then pure ()
    else do
      file <- privateFile path
      write Atomic (Just 0o600) file content
      atomically (writeTVar metrics.written content)

-- PersistentVolumes that are still mounted with a replaced client.
outdatedVolumes :: [Text] -> [String]
outdatedVolumes found = "# TYPE idr_csi_outdated_volumes gauge" : map outdatedVolume found

outdatedVolume :: Text -> String
outdatedVolume name = "idr_csi_outdated_volumes{volume=\"" ++ T.unpack name ++ "\"} 1"
