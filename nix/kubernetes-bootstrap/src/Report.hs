{-# LANGUAGE OverloadedStrings #-}

-- What the last run did, as metrics files for the telemetry collector. A
-- run that cannot write them ends as it would without them.
module Report (Report, Operation (..), newReport, count, timed, finish) where

import Control.Exception (finally)
import Control.Monad (when)
import Data.IORef
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (encodeState, readSaved)
import System.FilePath ((</>))
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

-- Count attempts at the client boundary, including discovery. A kubectl
-- invocation may make several requests of its own.
data Operation = Get | Kubectl | Written | Removed deriving (Eq, Ord)

data Report = Report
  { directory :: Maybe FilePath,
    started :: Double,
    phases :: IORef (Map.Map Text Double),
    counts :: IORef (Map.Map Operation Int)
  }

newReport :: Maybe FilePath -> IO Report
newReport path = Report path <$> getMonotonicTime <*> newIORef Map.empty <*> newIORef Map.empty

count :: Report -> Operation -> IO ()
count report op = modifyIORef' (counts report) (Map.insertWith (+) op 1)

-- Also counts a phase that fails or is repeated.
timed :: Report -> Text -> IO a -> IO a
timed report phase action = do
  start <- getMonotonicTime
  action `finally` do
    end <- getMonotonicTime
    modifyIORef' (phases report) (Map.insertWith (+) phase (end - start))

-- A deployment's look for damage follows its installation within seconds.
-- Keep the installation or repair figures separately across that next run.
finish :: Report -> Text -> IO ()
finish report outcome = case directory report of
  Nothing -> pure ()
  Just path -> do
    result <- trySync (publish path)
    either (logLine . ("Cannot write the run's metrics: " ++) . describe) pure result
  where
    publish path = do
      now <- getPOSIXTime
      end <- getMonotonicTime
      spent <- readIORef (phases report)
      operations <- readIORef (counts report)
      times <- getProcessTimes
      ticks <- getSysVar ClockTick
      let cpu = sum [realToFrac (f times) | f <- [userTime, systemTime, childUserTime, childSystemTime]] / fromIntegral ticks :: Double
          -- The collector can miss entire runs between scrapes.
          totals = path </> "totals.json"
      (runs, consumed) <- fromMaybe (0 :: Integer, 0) <$> readSaved 1 totals
      let metric kind name samples = ("# TYPE idr_kubernetes_bootstrap_" <> name <> " " <> kind) : [("idr_kubernetes_bootstrap_" <> name <> labels <> " " <> value) | (labels, value) <- samples]
          gauge = metric "gauge"
          label k v = "{" <> k <> "=\"" <> v <> "\"}"
          number :: (Show a) => a -> Text
          number = T.pack . show
          amount op = number (Map.findWithDefault 0 op operations)
          changed = outcome `elem` ["installed", "repaired"]
          costs prefix =
            gauge (prefix <> "seconds") [(label "outcome" outcome, number (end - started report))]
              ++ gauge (prefix <> "cpu_seconds") [("", number cpu)]
              ++ gauge (prefix <> "phase_seconds") [(label "phase" p, number s) | (p, s) <- Map.toList spent]
              ++ gauge (prefix <> "gets") [("", amount Get)]
              ++ gauge (prefix <> "kubectl_calls") [("", amount Kubectl)]
              ++ gauge (prefix <> "objects") [(label "action" "written", amount Written), (label "action" "removed", amount Removed)]
          save file bytes = do
            written <- trySync (privateFile file >>= \target -> write Atomic (Just 0o644) target bytes)
            either (logLine . (("Cannot write " ++ file ++ ": ") ++) . describe) pure written
          metrics file = save (path </> file) . T.encodeUtf8 . T.unlines
      save totals (encodeState 1 (runs + 1, consumed + cpu))
      metrics "metrics.prom" $
        gauge "run_failed" [("", if changed || outcome == "unchanged" then "0" else "1")]
          ++ gauge "run_outcome" [(label "outcome" o, if o == outcome then "1" else "0") | o <- ["installed", "repaired", "unchanged", "unavailable", "failed"]]
          ++ gauge "run_end_timestamp_seconds" [("", number (realToFrac now :: Double))]
          ++ metric "counter" "runs_total" [("", number (runs + 1))]
          ++ metric "counter" "cpu_seconds_total" [("", number (consumed + cpu))]
          ++ costs "last_run_"
      when changed (metrics "install.prom" (costs "run_"))
