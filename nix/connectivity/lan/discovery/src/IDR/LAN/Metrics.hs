-- Counters for the telemetry collector.
module IDR.LAN.Metrics (Counters, newCounters, count, add, timed, export, bootMillis) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVarIO)
import Control.Monad (forever)
import Data.ByteString.Char8 qualified as B
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import IDR.Common.File qualified as File
import System.Clock (Clock (Boottime), getTime, toNanoSecs)
import System.Posix.Process (getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

type Counters = TVar (Map String Double)

-- Every counter starts at zero, so that a first event shows as an increase.
newCounters :: IO Counters
newCounters =
  newTVarIO . Map.fromList $
    map
      (,0)
      [ "queries_total",
        "answers_total",
        "signatures_total",
        "signatures_refused_total",
        "signatures_rejected_total",
        "refreshes_total",
        "refresh_seconds_total",
        "challenge_seconds_total",
        "offers_dropped_total",
        "challenges_total{result=\"proven\"}",
        "challenges_total{result=\"silent\"}"
      ]

add :: Counters -> String -> Double -> IO ()
add counters name amount = atomically (modifyTVar' counters (Map.insertWith (+) name amount))

count :: Counters -> String -> IO ()
count counters name = add counters name 1

timed :: Counters -> String -> IO a -> IO a
timed counters name action = do
  began <- bootMillis
  result <- action
  ended <- bootMillis
  result <$ add counters name (fromIntegral (ended - began) / 1000)

-- Also counts while the machine sleeps, when addresses expire as well.
bootMillis :: IO Integer
bootMillis = (`div` 1000000) . toNanoSecs <$> getTime Boottime

export :: Counters -> FilePath -> IO [(String, Double)] -> IO ()
export counters path gauges = do
  file <- File.privateFile path
  ticks <- getSysVar ClockTick
  forever $ do
    usage <- getProcessTimes
    counted <- readTVarIO counters
    current <- gauges
    let cpu = realToFrac (userTime usage + systemTime usage) / fromIntegral ticks
        rows = Map.toList counted ++ current ++ [("cpu_seconds_total", cpu)]
    File.write File.Atomic (Just 0o600) file (B.pack (concat ["idr_lan_" ++ name ++ " " ++ show value ++ "\n" | (name, value) <- rows]))
    threadDelay 30000000
