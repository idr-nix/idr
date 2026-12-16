{-# LANGUAGE OverloadedStrings #-}

-- What the last run did, as a metrics file for the telemetry collector. A
-- run that cannot write it ends as it would without it. The main unit and
-- the pass after a deployment keep a file each, which the collector merges:
-- every sample identifies which one ran it. The recovery unit
-- repeats a run whose file has the outcome "waiting".
module Report (Report, newReport, tally, requestCounts, timed, since, finish) where

import Control.Exception (finally)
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
import System.FilePath (replaceExtension)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

data Report = Report
  { file :: Maybe FilePath,
    trigger :: Text,
    phases :: IORef (Map.Map Text Double),
    -- The rollback decision uses only the tally of actual changes.
    tally :: IORef (Map.Map Text Int),
    requestCounts :: IORef (Map.Map Text Int)
  }

newReport :: Maybe FilePath -> Text -> IO Report
newReport path cause = Report path cause <$> newIORef Map.empty <*> newIORef Map.empty <*> newIORef Map.empty

-- Also counts a phase that fails or times out.
timed :: Report -> Text -> IO a -> IO a
timed report phase action = do
  start <- getMonotonicTime
  action `finally` since report phase start

-- A phase that began at this monotonic time ends now.
since :: Report -> Text -> Double -> IO ()
since report phase start = do
  end <- getMonotonicTime
  modifyIORef' (phases report) (Map.insertWith (+) phase (end - start))

-- The outcome is "applied", "unchanged", "unavailable" (the API or the
-- lock was not available), "waiting" (for bootstrap's part of the
-- declaration, or for workers to import images), "skipped" (a repair of a
-- declaration that has not succeeded) or "failed". A skipped repair counts
-- as failed, so that it does not hide the run before it.
finish :: Report -> Double -> Int -> Text -> IO ()
finish report start declared outcome = case file report of
  Nothing -> pure ()
  Just path -> do
    now <- getPOSIXTime
    end <- getMonotonicTime
    spent <- readIORef (phases report)
    objects <- readIORef (tally report)
    calls <- readIORef (requestCounts report)
    usage <- trySync $ do
      times <- getProcessTimes
      ticks <- getSysVar ClockTick
      pure (sum [realToFrac (f times) | f <- [userTime, systemTime, childUserTime, childSystemTime]] / fromIntegral ticks :: Double)
    -- Short runs can fall between scrapes. Starts and reloads share a
    -- unit, while the background pass can finish alongside it.
    let totals = replaceExtension path "json"
        unit = if trigger report == "deployment" then "pass" else "service"
    (runs, consumed) <- fromMaybe (0 :: Integer, 0) <$> readSaved 1 totals
    let cpuTotal = consumed + either (const 0) id usage
        counter name value = ["# TYPE idr_kubernetes_state_" <> name <> " counter", "idr_kubernetes_state_" <> name <> "{run=\"" <> unit <> "\"} " <> value]
        metric name samples = ("# TYPE idr_kubernetes_state_" <> name <> " gauge") : [("idr_kubernetes_state_" <> name <> labels extra <> " " <> value) | (extra, value) <- samples]
        labels extra = "{" <> T.intercalate "," [k <> "=\"" <> v <> "\"" | (k, v) <- ("trigger", trigger report) : extra] <> "}"
        number :: (Show a) => a -> Text
        number = T.pack . show
        body =
          T.unlines $
            metric "run_failed" [([], if outcome `elem` ["applied", "unchanged"] then "0" else "1")]
              ++ counter "runs_total" (number (runs + 1))
              ++ counter "cpu_seconds_total" (number cpuTotal)
              ++ metric "run_outcome" [([("outcome", o)], if o == outcome then "1" else "0") | o <- ["applied", "unchanged", "unavailable", "waiting", "skipped", "failed"]]
              ++ metric "run_end_timestamp_seconds" [([], number (realToFrac now :: Double))]
              ++ metric "run_seconds" [([], number (end - start))]
              ++ metric "run_cpu_seconds" [([], number cpu) | Right cpu <- [usage]]
              ++ metric "run_phase_seconds" [([("phase", p)], number s) | (p, s) <- Map.toList spent]
              ++ metric "run_requests" [([("kind", k)], number (Map.findWithDefault 0 k calls)) | k <- ["read", "dry_run", "write"]]
              ++ metric "run_objects" (([("action", "declared")], number declared) : [([("action", a)], number (Map.findWithDefault 0 a objects)) | a <- ["created", "changed", "removed"]])
        save destination bytes = do
          written <- trySync (privateFile destination >>= \target -> write Atomic (Just 0o644) target bytes)
          either (logLine . ("Cannot write the run's metrics: " ++) . describe) pure written
    save path (T.encodeUtf8 body)
    save totals (encodeState 1 (runs + 1, cpuTotal))
