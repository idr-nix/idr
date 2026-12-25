{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Observes the physical network for clients in other network namespaces: the
-- host's addresses and routing, and which UDP targets answer.
module Main (main) where

import Control.Concurrent (forkIOWithUnmask, threadDelay)
import Control.Concurrent.Async (concurrently_, race_)
import Control.Concurrent.STM
import Control.Exception (SomeException, mask_, try)
import Control.Monad (forever, void, when)
import Data.ByteString.Char8 qualified as B
import Data.Text.Encoding qualified as T
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Underlay.Addresses (HostAddresses)
import IDR.Underlay.Probe qualified as Probe
import IDR.Underlay.Protocol qualified as P
import IDR.Underlay.SocketActivation (requireSocket, withActivatedSockets)
import IDR.Underlay.Watch (watchAddresses)
import Network.Socket
import System.Environment (getArgs)
import System.Posix.Process (ProcessTimes (..), getProcessTimes)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

data Metrics = Metrics
  { collections, failures, probes, clients :: Int,
    collecting :: Double
  }
  deriving (Eq)

main :: IO ()
main =
  getArgs >>= \case
    [metricsFile] -> withActivatedSockets $ \sockets ->
      byFamily sockets >>= \case
        ([netlink], [listener]) -> serve metricsFile netlink listener
        _ -> fail "idr-underlay requires one netlink and one unix socket"
    _ -> fail "usage: idr-underlay METRICS-FILE"
  where
    byFamily sockets = do
      families <- mapM (fmap (unpackFamily . fromIntegral) . (`getSocketOption` SoDomain)) sockets
      pure ([s | (AF_ROUTE, s) <- zip families sockets], [s | (AF_UNIX, s) <- zip families sockets])

serve :: FilePath -> Socket -> Socket -> IO ()
serve metricsFile netlink listener = do
  requireSocket [AF_ROUTE] Raw netlink
  requireSocket [AF_UNIX] Stream listener
  metrics <- newTVarIO (Metrics 0 0 0 0 0)
  current <- newTVarIO Nothing
  let count = atomically . modifyTVar' metrics
      collected seconds outcome = do
        case outcome of
          Right found -> atomically $ do
            known <- readTVar current
            when (known /= Just found) (writeTVar current (Just found))
          Left err -> logLine ("Could not collect host addresses: " ++ describe err)
        count $ \m ->
          m
            { collections = collections m + 1,
              failures = failures m + either (const 1) (const 0) outcome,
              collecting = collecting m + seconds
            }
      sent n = when (n > 0) $ count $ \m -> m {probes = probes m + n}
      connected n = count $ \m -> m {clients = clients m + n}
  concurrently_ (watchAddresses netlink collected) $
    concurrently_ (accepting listener connected (client current sent)) (exporting metricsFile metrics)

accepting :: Socket -> (Int -> IO ()) -> (Socket -> IO ()) -> IO a
accepting listener connected action = do
  withFdSocket listener setNonBlockIfNeeded
  forever $
    trySync (mask_ (accept listener >>= start . fst)) >>= \case
      Right () -> pure ()
      Left err -> do
        logLine ("Could not accept a client: " ++ describe err)
        threadDelay 1000000
  where
    start sock = do
      connected 1
      void $ forkIOWithUnmask $ \unmask -> do
        outcome <- try @SomeException (unmask (action sock))
        close sock
        connected (-1)
        either (logLine . ("A client left: " ++) . describe) pure outcome

-- Each client has probes of its own, which end with its connection.
client :: TVar (Maybe HostAddresses) -> (Int -> IO ()) -> Socket -> IO ()
client current sent sock = P.withMessages sock $ \next -> do
  first <- next
  request <- newTVarIO first
  failing <- newTVarIO (P.unhealthy first)
  let prober =
        Probe.Prober
          { Probe.payload = T.encodeUtf8 (P.payload first),
            Probe.destinations = P.targets <$> readTVar request,
            Probe.unhealthy = failing,
            Probe.sent = sent
          }
      receiving = forever $ do
        changed <- next
        when (P.payload changed /= P.payload first) $ fail "a client cannot change its payload"
        atomically (writeTVar request changed)
      sending previous = do
        state <- atomically $ do
          state <- P.State <$> (readTVar current >>= maybe retry pure) <*> readTVar failing
          check (previous /= Just state)
          pure state
        P.sendMessage sock state
        sending (Just state)
  race_ receiving (race_ (Probe.probe prober) (sending Nothing))

-- After each collection, and otherwise every 30 seconds.
exporting :: FilePath -> TVar Metrics -> IO a
exporting path metrics = do
  ticks <- fromIntegral <$> getSysVar ClockTick
  let loop = do
        m <- readTVarIO metrics
        times <- getProcessTimes
        let cpu = sum (map fromEnumTicks [userTime times, systemTime times, childUserTime times, childSystemTime times]) / ticks
        written <- trySync (privateFile path >>= \file -> write Atomic (Just 0o644) file (render m cpu))
        either (logLine . ("Could not write metrics: " ++) . describe) pure written
        due <- registerDelay 30000000
        atomically $
          (readTVar due >>= check) `orElse` (readTVar metrics >>= check . (/= collections m) . collections)
        loop
  loop
  where
    fromEnumTicks = realToFrac :: (Real t) => t -> Double

render :: Metrics -> Double -> B.ByteString
render m cpu =
  B.unlines $
    concat
      [ metric "collections_total" "counter" "Collections of the host's addresses and routing." (show (collections m)),
        metric "collection_failures_total" "counter" "Collections that failed." (show (failures m)),
        metric "collection_seconds_total" "counter" "Time spent collecting." (show (collecting m)),
        metric "probes_total" "counter" "UDP health probes sent." (show (probes m)),
        metric "clients" "gauge" "Connected clients." (show (clients m)),
        metric "cpu_seconds_total" "counter" "CPU time of the service and its helpers." (show cpu)
      ]
  where
    metric name kind help value =
      let full = "idr_underlay_" <> name
       in ["# HELP " <> full <> " " <> help, "# TYPE " <> full <> " " <> kind, full <> " " <> B.pack value]
