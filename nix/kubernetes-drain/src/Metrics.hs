{-# LANGUAGE OverloadedStrings #-}

-- Metrics of this process, kept in memory and published as a file.
module Metrics (gauges, count, observeSeconds, flush, publishFile) where

import Control.Exception (IOException, displayException, handle)
import Data.ByteString qualified as B
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import IDR.Common.Log (logLine)
import System.Directory (renameFile)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

type Labels = [(Text, Text)]

data Family = Family Text (Map Labels Double)

{-# NOINLINE registry #-}
registry :: IORef (Map Text Family)
registry = unsafePerformIO (newIORef Map.empty)

-- All samples of a gauge, so that a vanished label set does not linger.
gauges :: Text -> [(Labels, Double)] -> IO ()
gauges name values = atomicModifyIORef' registry (\r -> (Map.insert name (Family "gauge" (Map.fromList values)) r, ()))

count :: Text -> Labels -> Double -> IO ()
count name labels n = atomicModifyIORef' registry (\r -> (Map.insertWith add name (Family "counter" (Map.singleton labels n)) r, ()))
  where
    add (Family _ new) (Family _ old) = Family "counter" (Map.unionWith (+) new old)

observeSeconds :: Text -> Labels -> Double -> IO ()
observeSeconds name labels seconds = count (name <> "_seconds_total") labels seconds >> count (name <> "_total") labels 1

-- A failed metrics write must neither stop the controller nor leave a
-- worker's turn unfinished. The next write publishes the latest state.
publishFile :: FilePath -> IO [Text] -> IO ()
publishFile path gather =
  handle (logLine . ("Cannot publish drain metrics: " ++) . displayException @IOException) $ do
    samples <- gather
    let next = path ++ ".next"
    B.writeFile next (T.encodeUtf8 (T.unlines samples))
    renameFile next path

flush :: FilePath -> IO ()
flush path = publishFile path $ do
  -- Include the processes that read worker registrations.
  times <- getProcessTimes
  ticks <- getSysVar ClockTick
  let cpu = sum [realToFrac (f times) | f <- [userTime, systemTime, childUserTime, childSystemTime]] / fromIntegral ticks
  families <- readIORef registry
  pure (concatMap render (("idr_kubernetes_drain_cpu_seconds_total", Family "counter" (Map.singleton [] cpu)) : Map.toList families))
  where
    render (name, Family kind' values) = ("# TYPE " <> name <> " " <> kind') : [name <> labelled labels <> " " <> T.pack (show v) | (labels, v) <- Map.toList values]
    labelled [] = ""
    labelled ls = "{" <> T.intercalate "," [k <> "=\"" <> T.concatMap escape v <> "\"" | (k, v) <- ls] <> "}"
    escape = \c -> case c of
      '"' -> "\\\""
      '\\' -> "\\\\"
      '\n' -> "\\n"
      _ -> T.singleton c
