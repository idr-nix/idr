-- Prometheus metrics in a file that the telemetry collector reads.
module Metrics (Metrics, Sample (..), new, observe, reaped, render) where

import Control.Concurrent.STM
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, doubleDec, integerDec, string7, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map

data Metrics = Metrics {requests :: TVar (Map (String, String) Durations), waits :: TVar Double, orphans :: TVar Integer}

data Durations = Durations {count :: !Integer, total :: !Double, buckets :: ![Integer]}

data Sample = Sample
  { command, outcome :: String,
    -- Seconds until the work began, and until the answer.
    waited, duration :: Double
  }

bounds :: [Double]
bounds = [0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120]

new :: IO Metrics
new = Metrics <$> newTVarIO Map.empty <*> newTVarIO 0 <*> newTVarIO 0

observe :: Metrics -> Sample -> STM ()
observe m s = do
  modifyTVar' m.waits (+ s.waited)
  modifyTVar' m.requests (Map.insertWith (const add) (s.command, s.outcome) (add empty))
  where
    empty = Durations 0 0 (map (const 0) bounds)
    add d = Durations (d.count + 1) (d.total + s.duration) (zipWith (\b n -> if s.duration <= b then n + 1 else n) bounds d.buckets)

reaped :: Metrics -> STM ()
reaped m = modifyTVar' m.orphans (+ 1)

-- With the number of requests in progress, the attachments held, and the CPU
-- seconds that the broker and the finished plugins used.
render :: Metrics -> Int -> Int -> (Double, Double) -> STM ByteString
render m active held (own, children) = do
  durations <- readTVar m.requests
  waited <- readTVar m.waits
  gone <- readTVar m.orphans
  pure . BL.toStrict . toLazyByteString $
    family "idr_cni_request_duration_seconds" "histogram" "Time from a connection of the worker's CNI plugin to its answer."
      <> foldMap histogram (Map.toList durations)
      <> single "idr_cni_wait_seconds_total" "counter" "Time that requests waited for their turn." (doubleDec waited)
      <> single "idr_cni_requests_running" "gauge" "Requests in progress." (integerDec (toInteger active))
      <> single "idr_cni_attachments" "gauge" "Sandbox interfaces that the broker has on record." (integerDec (toInteger held))
      <> single "idr_cni_orphans_removed_total" "counter" "Attachments removed after their worker's namespaces ended." (integerDec gone)
      <> family "idr_cni_cpu_seconds_total" "counter" "CPU time of the broker and of the plugins that it ran."
      <> line "idr_cni_cpu_seconds_total" [("process", "broker")] (doubleDec own)
      <> line "idr_cni_cpu_seconds_total" [("process", "plugin")] (doubleDec children)
  where
    single name kind help value = family name kind help <> line name [] value
    histogram ((command, outcome), d) =
      let labels = [("command", command), ("outcome", outcome)]
          name = "idr_cni_request_duration_seconds"
       in mconcat [line (name ++ "_bucket") (labels ++ [("le", show b)]) (integerDec n) | (b, n) <- zip bounds d.buckets]
            <> line (name ++ "_bucket") (labels ++ [("le", "+Inf")]) (integerDec d.count)
            <> line (name ++ "_sum") labels (doubleDec d.total)
            <> line (name ++ "_count") labels (integerDec d.count)

family :: String -> String -> String -> Builder
family name kind help = string7 ("# HELP " ++ name ++ " " ++ help ++ "\n# TYPE " ++ name ++ " " ++ kind ++ "\n")

line :: String -> [(String, String)] -> Builder -> Builder
line name labels value = string7 (name ++ braces) <> string7 " " <> value <> string7 "\n"
  where
    braces
      | null labels = ""
      | otherwise = "{" ++ foldr1 (\a b -> a ++ "," ++ b) [k ++ "=\"" ++ v ++ "\"" | (k, v) <- labels] ++ "}"
