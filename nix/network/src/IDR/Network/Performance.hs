{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Network.Performance (Stats, start, record, render, deployment, deploymentMetrics, enqueue, flush) where

import Control.Monad (forM, forM_, unless)
import Data.Aeson
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.List (isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (filterBytes)
import IDR.Common.State (readSaved)
import IDR.Network.Kernel (runtime, state)
import System.Directory (createDirectoryIfMissing, renameFile)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import Text.Printf (printf)

-- The metrics timer can miss entire passes. Count at the point of work.
data Stats = Stats
  { triggers :: Map String Int,
    scans :: Map String Int,
    notices :: Map String Int,
    phases :: Map String Double,
    busy :: Double,
    cpu :: Double,
    slow :: Double,
    latest :: [(String, Double)]
  }
  deriving (Generic, FromJSON, ToJSON)

-- Measure the barriers, not the sum of time spent in concurrent workers.
start :: Double -> IO (String -> IO (), IO [(String, Double)])
start began = do
  ticks <- newIORef (began, [])
  let mark name = do
        now <- getMonotonicTime
        (before, xs) <- readIORef ticks
        writeIORef ticks (now, (name, now - before) : xs)
  pure (mark, reverse . snd <$> readIORef ticks)

record :: Maybe Stats -> Map String Int -> String -> String -> Double -> [(String, Double)] -> IO Stats
record previous notices trigger scope elapsed samples = do
  times <- getProcessTimes
  ticks <- getSysVar ClockTick
  let seconds = sum [realToFrac (f times) | f <- [userTime, systemTime, childUserTime, childSystemTime]] / fromIntegral ticks
      old = fromMaybe (Stats M.empty M.empty M.empty M.empty 0 0 0 []) previous
  stamp <- if elapsed >= 10 then realToFrac <$> getPOSIXTime else pure old.slow
  pure
    Stats
      { triggers = M.insertWith (+) trigger 1 old.triggers,
        notices = notices,
        scans = M.insertWith (+) scope 1 old.scans,
        phases = M.unionWith (+) (M.fromList samples) old.phases,
        busy = old.busy + elapsed,
        cpu = seconds,
        slow = stamp,
        latest = samples
      }

render :: Stats -> [String]
render s =
  [ "idr_network_reconcile_busy_seconds_total " ++ show s.busy,
    "idr_network_cpu_seconds_total " ++ show s.cpu,
    "idr_network_last_slow_reconcile_timestamp_seconds " ++ show s.slow
  ]
    ++ series "passes_total" "trigger" s.triggers
    ++ series "notifications_total" "kind" s.notices
    ++ series "scans_total" "scope" s.scans
    ++ series "phase_seconds_total" "phase" s.phases
    ++ series "phase_seconds" "phase" (M.fromList s.latest)
  where
    series metric label values = ["idr_network_" ++ metric ++ "{" ++ label ++ "=" ++ show name ++ "} " ++ show v | (name, v) <- M.toList values]

data Wait = Wait {elapsed :: Double, completed :: Double, success :: Bool, count :: Int, total :: Double, buckets :: [Int]}
  deriving (Generic, FromJSON, ToJSON)

bounds :: [Double]
bounds = [0.5, 1, 2, 5, 10, 30, 60, 90]

-- Each oneshot owns its own counter across daemon restarts in a switch.
deployment :: String -> Double -> Bool -> IO ()
deployment action began ok = do
  elapsed <- subtract began <$> getMonotonicTime
  completed <- realToFrac <$> getPOSIXTime
  let file = action ++ "-timing.json"
  before <- fromMaybe (Wait 0 0 True 0 0 (repeat 0)) <$> readSaved 1 (runtime </> file)
  let counts = zipWith (\bound n -> n + fromEnum (elapsed <= bound)) bounds before.buckets
  state file (Wait elapsed completed ok (before.count + 1) (before.total + elapsed) counts)
  enqueue action (fromIntegral before.count) elapsed ok [] []

deploymentMetrics :: IO [String]
deploymentMetrics = fmap concat . forM ["prepare", "commit"] $ \action -> do
  saved <- readSaved 1 (runtime </> (action ++ "-timing.json")) :: IO (Maybe Wait)
  let emit metric labels v = "idr_network_" ++ metric ++ "{action=" ++ show action ++ labels ++ "} " ++ show v
  pure $ case saved of
    Nothing -> []
    Just w ->
      [ emit "last_wait_seconds" "" w.elapsed,
        emit "last_wait_timestamp_seconds" "" w.completed,
        emit "last_wait_success" "" (fromEnum w.success),
        emit "wait_seconds_count" "" w.count,
        emit "wait_seconds_sum" "" w.total,
        emit "wait_seconds_bucket" ",le=\"+Inf\"" w.count
      ]
        ++ zipWith (\b -> emit "wait_seconds_bucket" (",le=" ++ show (show b))) bounds w.buckets

-- OTLP/HTTP JSON. No command lines, addresses or rules leave the daemon.
enqueue :: String -> Integer -> Double -> Bool -> [(String, String)] -> [(String, Double)] -> IO ()
enqueue action sequenceNumber elapsed ok tags phases = do
  endpoint <- lookupEnv "IDR_NETWORK_OTLP_HTTP"
  forM_ endpoint $ \_ -> do
    result <- trySync $ do
      trace <- B.filter (/= '-') . B.take 36 <$> B.readFile "/proc/sys/kernel/random/uuid"
      end <- realToFrac <$> getPOSIXTime
      let began = end - elapsed
          nanos t = show (round (t * 1e9) :: Integer)
          ident i = printf "%016x" i :: String
          attr (key, v) = object ["key" .= key, "value" .= object ["stringValue" .= v]]
          spanOf i name a b =
            object $
              [ "traceId" .= B.unpack trace,
                "spanId" .= ident i,
                "name" .= ("network." ++ name),
                "kind" .= (1 :: Int),
                "startTimeUnixNano" .= nanos a,
                "endTimeUnixNano" .= nanos b
              ]
                ++ if i == (1 :: Int)
                  then ["attributes" .= map attr tags, "status" .= object ["code" .= (if ok then 1 else 2 :: Int)]]
                  else ["parentSpanId" .= ident (1 :: Int)]
          starts = scanl (+) began (map snd phases)
          spans = spanOf 1 action began end : zipWith3 (\i (name, d) a -> spanOf i name a (a + d)) [2 ..] phases starts
          -- A pass cannot start more often than every 250 ms. Keep at
          -- least one 30-second scrape interval even if Alloy is late.
          slot = action ++ "-" ++ show (mod sequenceNumber 128) ++ ".json"
      createDirectoryIfMissing True queue
      state ("traces" </> slot) spans
    either (logLine . describe) pure result

queue :: FilePath
queue = runtime </> "traces"

-- The collector depends on the network. Only the metrics timer contacts
-- it, after publishing metrics. Claim a batch before reading it so that
-- acknowledgement cannot remove a newer pass written to the same slot.
flush :: IO ()
flush = do
  endpoint <- lookupEnv "IDR_NETWORK_OTLP_HTTP"
  forM_ endpoint $ \url -> do
    result <- trySync $ do
      files <- File.listIfPresent queue
      forM_ (filter (isSuffixOf ".json") files) $ \f ->
        renameFile (queue </> f) (queue </> f ++ ".sending")
      sending <- filter (isSuffixOf ".sending") <$> File.listIfPresent queue
      unless (null sending) $ do
        spans <- catMaybes <$> mapM (readSaved 1 . (queue </>)) sending :: IO [[Value]]
        let resource = object ["attributes" .= [object ["key" .= ("service.name" :: String), "value" .= object ["stringValue" .= ("idr-networkd" :: String)]]]]
            body = object ["resourceSpans" .= [object ["resource" .= resource, "scopeSpans" .= [object ["spans" .= concat spans]]]]]
        (code, _, _) <- filterBytes "curl" ["-q", "--noproxy", "*", "--max-time", "3", "-fsS", "-H", "Content-Type: application/json", "--data-binary", "@-", url] (BL.toStrict (encode body))
        unless (code == ExitSuccess) (fail ("OTLP export: " ++ show code))
        mapM_ (File.removeIfExists . (queue </>)) sending
    either (logLine . describe) pure result
