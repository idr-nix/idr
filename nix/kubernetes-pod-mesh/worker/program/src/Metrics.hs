{-# LANGUAGE OverloadedStrings #-}

-- Totals for the Prometheus text file. Nothing here waits for its delivery.
module Metrics (Metrics, newMetrics, count, add, gauge, timed, render) where

import Control.Concurrent.STM
import Control.Exception (onException)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)

type Labels = [(Text, Text)]

newtype Metrics = Metrics (TVar (Map (Text, Labels) Double))

newMetrics :: IO Metrics
newMetrics = Metrics <$> newTVarIO Map.empty

add :: Metrics -> Text -> Labels -> Double -> IO ()
add (Metrics values) name labels n = atomically (modifyTVar' values (Map.insertWith (+) (name, labels) n))

count :: Metrics -> Text -> Labels -> IO ()
count metrics name labels = add metrics name labels 1

gauge :: Metrics -> Text -> Labels -> Double -> IO ()
gauge (Metrics values) name labels n = atomically (modifyTVar' values (Map.insert (name, labels) n))

-- Counts an operation by result and adds up its duration.
timed :: Metrics -> Text -> IO a -> IO a
timed metrics phase action = do
  start <- getMonotonicTime
  let finish result = do
        end <- getMonotonicTime
        add metrics "operation_seconds_total" [("phase", phase)] (end - start)
        count metrics "operations_total" [("phase", phase), ("result", result)]
  value <- action `onException` finish "error"
  value <$ finish "ok"

render :: Labels -> Metrics -> IO Text
render common (Metrics values) = T.unlines . concatMap family' . Map.toList . grouped <$> readTVarIO values
  where
    grouped found = Map.fromListWith (flip (++)) [(name, [(labels, value)]) | ((name, labels), value) <- Map.toList found]
    family' (name, samples) =
      ("# TYPE idr_pod_mesh_" <> name <> " " <> (if "_total" `T.isSuffixOf` name then "counter" else "gauge"))
        : ["idr_pod_mesh_" <> name <> "{" <> T.intercalate "," [k <> "=" <> T.pack (show v) | (k, v) <- common ++ labels] <> "} " <> T.pack (show value) | (labels, value) <- samples]
