-- A controller sees cumulative kernel counters per CHILD_SA. Keep only the
-- current generation of children and the traffic already charged to the site.
module IDR.IPsec.Metrics (Sample (..), withReporter) where

import Control.Concurrent (forkIO, killThread, newEmptyMVar, takeMVar, tryPutMVar)
import Control.Exception (bracket)
import Control.Monad (guard, unless, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.Map.Strict qualified as M
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Common.File qualified as File
import IDR.Common.Log (logLine, trySync)
import IDR.IPsec.Vici qualified as Vici
import System.CPUTime (getCPUTime)

data Sample = Sample
  { expected :: Bool,
    initiated :: Bool,
    children :: Maybe [Vici.Message]
  }

data Traffic = Traffic !Integer !Integer !Integer !Integer

data Totals = Totals
  { observations :: !Int,
    initiations :: !Int,
    duration :: !Word64,
    transferred :: !Traffic
  }

combine :: (Integer -> Integer -> Integer) -> Traffic -> Traffic -> Traffic
combine op (Traffic a b c d) (Traffic w x y z) = Traffic (op a w) (op b x) (op c y) (op d z)

zero :: Traffic
zero = Traffic 0 0 0 0

type Usage = M.Map ByteString Traffic

-- A CHILD_SA being negotiated has no usage fields. A missing field on an
-- installed child invalidates the sample, not the previous counter baseline.
snapshot :: [Vici.Message] -> Maybe (Bool, Usage)
snapshot items = do
  states <- traverse (Vici.atom "state") items
  let up = any (`elem` ["INSTALLED", "REKEYING"]) states
  samples <- traverse usage [c | (state, c) <- zip states items, state `elem` ["INSTALLED", "REKEYING", "REKEYED", "DELETING", "DELETED"]]
  pure (up, M.fromListWith (combine max) samples)
  where
    usage child = do
      key <- Vici.atom "uniqueid" child
      let counter name = do
            (value, rest) <- Vici.atom name child >>= B.readInteger
            guard (B.null rest && value >= 0)
            pure value
      traffic <- Traffic <$> counter "bytes-in" <*> counter "bytes-out" <*> counter "packets-in" <*> counter "packets-out"
      pure (key, traffic)

publish :: FilePath -> Bool -> Bool -> Totals -> IO ()
publish path up wanted totals = do
  cpu <- getCPUTime
  file <- File.privateFile path
  let Traffic received sent inbound outbound = transferred totals
      metric :: (Show b) => String -> b -> String
      metric name value = "idr_ipsec_" ++ name ++ " " ++ show value
  File.write File.Atomic Nothing file $
    B.pack $
      unlines
        [ metric "tunnel_up" (fromEnum up),
          metric "tunnel_expected" (fromEnum wanted),
          metric "received_bytes_total" received,
          metric "sent_bytes_total" sent,
          metric "received_packets_total" inbound,
          metric "sent_packets_total" outbound,
          metric "initiations_total" (initiations totals),
          metric "observations_total" (observations totals),
          metric "observation_seconds_total" (fromIntegral (duration totals) / 1e9 :: Double),
          metric "cpu_seconds_total" (fromIntegral cpu / 1e12 :: Double)
        ]

-- A blocked writer must never delay the readiness heartbeat or an initiation.
withReporter :: Maybe FilePath -> (IO (Sample -> IO ()) -> IO a) -> IO a
withReporter Nothing action = action (pure (const (pure ())))
withReporter (Just path) action = do
  queue <- newEmptyMVar
  let begin = do
        start <- getMonotonicTimeNSec
        pure $ \sample -> do
          end <- getMonotonicTimeNSec
          void (tryPutMVar queue (sample, end - start))
      loop old !totals state !lastWrite failed = do
        (sample, elapsed) <- takeMVar queue
        let count = observations totals + 1
            measured =
              totals
                { observations = count,
                  initiations = initiations totals + fromEnum (initiated sample),
                  duration = duration totals + elapsed
                }
        case children sample >>= snapshot of
          Nothing -> loop old measured state lastWrite failed
          Just (up, latest) -> do
            -- Keep the high water mark when a retiring child's counters
            -- briefly regress while both generations carry traffic.
            let previous key = M.findWithDefault zero key old
                current = M.mapWithKey (\key -> combine max (previous key)) latest
                charge total key usage = combine (+) total (combine (-) usage (previous key))
                updated = measured {transferred = M.foldlWithKey' charge (transferred totals) current}
                status = Just (up, expected sample)
                continue = loop current updated status
            if status /= state || initiated sample || count - lastWrite >= 5
              then
                trySync (publish path up (expected sample) updated) >>= \case
                  Right () -> continue count False
                  Left _ -> do
                    unless failed $ logLine "Could not publish IPsec observations"
                    continue count True
              else continue lastWrite failed
  bracket (forkIO (loop M.empty (Totals 0 0 0 zero) Nothing 0 False)) killThread (const (action begin))
