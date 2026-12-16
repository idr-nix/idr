{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Metrics (Stats, noStats, reconciled, wrote, render) where

import Data.ByteString (ByteString)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, diffUTCTime)
import Objects

data Stats = Stats {passes, failures :: Integer, seconds :: Double, writes :: Map Text Integer}

noStats :: Stats
noStats = Stats 0 0 0 Map.empty

reconciled :: Bool -> Double -> Stats -> Stats
reconciled failed took s = s {passes = s.passes + 1, failures = s.failures + if failed then 1 else 0, seconds = s.seconds + took}

wrote :: Text -> Stats -> Stats
wrote kind s = s {writes = Map.insertWith (+) kind 1 s.writes}

-- Conditions per binding, and the work that they took. Their reasons are a
-- label only while something is unfinished.
render :: UTCTime -> Double -> Stats -> [Binding] -> ByteString
render now cpu s bindings =
  TE.encodeUtf8 . T.unlines . concat $
    [ family "idr_pod_mesh_controller_reconciles_total" "counter" "Decisions about a binding." [([], shown s.passes)],
      family "idr_pod_mesh_controller_failures_total" "counter" "Decisions that failed and were retried." [([], shown s.failures)],
      family "idr_pod_mesh_controller_seconds_total" "counter" "Time spent on decisions and their API requests." [([], shown s.seconds)],
      family "idr_pod_mesh_controller_cpu_seconds_total" "counter" "CPU time of the controller process, including watches." [([], shown cpu)],
      family "idr_pod_mesh_controller_writes_total" "counter" "Changes sent to the Kubernetes API." [([("kind", k)], shown n) | (k, n) <- Map.toList s.writes],
      family "idr_pod_mesh_binding_approved" "gauge" "Whether the binding is approved." [(labels b, if holds "Approved" b then "1" else "0") | b <- bindings],
      family "idr_pod_mesh_binding_pods" "gauge" "Pods of the binding by state." [(labels b ++ [("state", k)], shown n) | b <- bindings, Just c <- [b.status.pods], (k, n) <- [("attached", c.attached), ("ready", c.ready), ("stale", c.stale), ("blocked", c.blocked)]],
      family "idr_pod_mesh_binding_unsettled_seconds" "gauge" "How long a change of the binding has been unfinished." [(labels b ++ [("reason", c.reason)], shown (realToFrac (diffUTCTime now c.lastTransitionTime) :: Double)) | b <- bindings, Just c <- [condition "Settled" b], c.status /= "True"]
    ]
  where
    labels b = [("binding", b.name), ("template", b.spec.template)]
    condition kind b = find ((== kind) . (.kind)) (fromMaybe [] b.status.conditions)
    holds kind b = fmap (.status) (condition kind b) == Just "True"
    shown :: (Show a) => a -> Text
    shown = T.pack . show
    family :: Text -> Text -> Text -> [([(Text, Text)], Text)] -> [Text]
    family name kind help samples =
      ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " " <> kind]
        ++ [name <> (if null ls then "" else "{" <> T.intercalate "," [k <> "=" <> shown v | (k, v) <- ls] <> "}") <> " " <> value | (ls, value) <- samples]
