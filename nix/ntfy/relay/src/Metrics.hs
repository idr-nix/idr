module Metrics (Stats (..), initial, change, report, clock) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM, forever)
import Data.ByteString.Char8 qualified as BS
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (logLine, trySync)
import System.CPUTime (getCPUTime)

data Stats = Stats
  { disconnected :: !Integer,
    pending :: !Integer,
    succeeded :: !Integer,
    attempts :: !Int,
    failures :: !Int,
    refused :: !Int,
    dropped :: !Int,
    elapsed :: !Double,
    total :: !Double
  }

clock :: IO Integer
clock = floor <$> getPOSIXTime

initial :: IO (IORef Stats)
initial = do
  now <- clock
  newIORef $ Stats now 0 0 0 0 0 0 0 0

change :: IORef Stats -> (Stats -> Stats) -> IO ()
change = modifyIORef'

report :: FilePath -> Map Text (IORef Stats) -> IO ()
report file counters = forever $ do
  now <- clock
  cpu <- getCPUTime
  routes <- forM (Map.toList counters) $ \(route, ref) -> do
    s <- readIORef ref
    let row key value = "idr_ntfy_relay_" <> key <> "{route=\"" <> T.unpack route <> "\"} " <> show value
    pure
      [ row "connected" (fromEnum (s.disconnected == 0)),
        row "disconnected_since_seconds" s.disconnected,
        row "pending_since_seconds" s.pending,
        row "attempts_total" s.attempts,
        row "failures_total" s.failures,
        row "refused_total" s.refused,
        row "dropped_total" s.dropped,
        row "last_success_seconds" s.succeeded,
        row "duration_seconds" s.elapsed,
        row "duration_seconds_total" s.total
      ]
  let header =
        [ "idr_ntfy_relay_up_timestamp_seconds " <> show now,
          "idr_ntfy_relay_cpu_seconds_total " <> show (fromIntegral cpu / 1e12 :: Double)
        ]
  trySync (privateFile file >>= \target -> write Atomic (Just 0o644) target (BS.pack (unlines (header ++ concat routes)))) >>= \case
    Left _ -> logLine "Cannot update relay metrics"
    Right () -> pure ()
  threadDelay 5000000
