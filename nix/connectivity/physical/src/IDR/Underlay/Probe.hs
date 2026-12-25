{-# LANGUAGE OverloadedStrings #-}

-- Whether UDP responders answer: each gets a payload that it sends back.
module IDR.Underlay.Probe (Target (..), Prober (..), probe) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM
import Control.Exception (bracket)
import Control.Monad (forM_, forever, void, when)
import Data.Aeson (FromJSON, ToJSON)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IP (IP (..), fromHostAddress, fromHostAddress6, toHostAddress, toHostAddress6)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Common.Log (trySync)
import IDR.Underlay.IP (parseIP)
import Network.Socket
import Network.Socket.ByteString (recvFrom, sendAllTo)

data Target = Target {address :: Text, port :: Int} deriving (Eq, Ord, Generic)

instance ToJSON Target

instance FromJSON Target

data Prober = Prober
  { payload :: ByteString,
    -- For each destination, its addresses in order of preference.
    destinations :: STM [[Target]],
    -- Starts as the set of an earlier prober.
    unhealthy :: TVar (Set.Set Target),
    -- Runs after each round with the number of probes it sent.
    sent :: Int -> IO ()
  }

-- Each 5 second round spreads its probes over 4 seconds and then waits for the
-- last replies. An address becomes unhealthy after 3 rounds without a reply and
-- healthy again after one reply. Each destination is probed up to its first
-- healthy address, so a steady state costs one probe per destination and
-- round. One socket per address family carries every probe. Unknown addresses
-- count as healthy, so a new destination is usable immediately.
probe :: Prober -> IO a
probe prober = do
  replies <- newIORef Set.empty
  saved <- readTVarIO (unhealthy prober)
  let opened family = withProbeSocket (payload prober) family replies
  opened AF_INET $ \v4 -> opened AF_INET6 $ \v6 -> do
    let loop rounds failures = do
          wanted <- atomically (destinations prober)
          let due = Set.toList (Set.fromList (concatMap (untilHealthy failures) wanted))
          writeIORef replies Set.empty
          spread (mapM_ (sendProbe (payload prober) v4 v6) . endpointOf) due
          threadDelay 1000000
          answered <- readIORef replies
          -- After a restart, a client can list its destinations over the first
          -- minute. Until then, failures of unlisted addresses are kept.
          let counted = Map.fromList [(t, misses failures answered t) | t <- due]
              unlisted = Map.withoutKeys failures (Set.fromList (concat wanted))
              next = if rounds < 12 then counted <> unlisted else counted
              failing = Map.keysSet (Map.filter (>= 3) next)
          atomically $ do
            published <- readTVar (unhealthy prober)
            when (published /= failing) (writeTVar (unhealthy prober) failing)
          sent prober (length due)
          loop (rounds + 1 :: Int) next
    loop 0 (Map.fromSet (const 3) saved)
  where
    -- Less preferred addresses are probed once the ones before them fail, and
    -- a failed preferred address keeps being probed so it can recover.
    untilHealthy failures addresses =
      let (failed, rest) = span (\t -> Map.findWithDefault 0 t failures >= 3) addresses
       in failed ++ take 1 rest

-- Consecutive rounds without a reply. A reply resets the count.
misses :: Map.Map Target Int -> Set.Set (IP, Int) -> Target -> Int
misses failures answered t
  | any (`Set.member` answered) (endpointOf t) = 0
  | otherwise = Map.findWithDefault 0 t failures + 1

-- Runs the action for each item, spread evenly over four seconds.
spread :: (a -> IO ()) -> [a] -> IO ()
spread _ [] = threadDelay 4000000
spread action items = forM_ items $ \item -> do
  action item
  threadDelay (4000000 `div` length items)

sendProbe :: ByteString -> Maybe Socket -> Maybe Socket -> (IP, Int) -> IO ()
sendProbe message v4 v6 (ip, health) = case ip of
  IPv4 a -> send v4 (SockAddrInet port (toHostAddress a))
  IPv6 a -> send v6 (SockAddrInet6 port 0 (toHostAddress6 a) 0)
  where
    port = fromIntegral health
    send sock to = forM_ sock $ \s -> void (trySync (sendAllTo s message to))

endpointOf :: Target -> Maybe (IP, Int)
endpointOf (Target host health) = (,health) <$> parseIP (T.unpack host)

-- The responder replies from the probed address and port, which identifies the
-- target. IPv4-mapped addresses use the dual-stack IPv6 socket. A family the
-- host cannot open leaves its targets unanswered.
withProbeSocket :: ByteString -> Family -> IORef (Set.Set (IP, Int)) -> (Maybe Socket -> IO a) -> IO a
withProbeSocket message family replies use = do
  opened <- trySync (socket family Datagram defaultProtocol)
  case opened of
    Left _ -> use Nothing
    Right sock -> bracket (pure sock) close $ \s -> do
      when (family == AF_INET6) $ setSocketOption s IPv6Only 0
      withAsync (receive s) (const (use (Just s)))
  where
    receive s = forever $ do
      reply <- trySync (recvFrom s (BS.length message + 1))
      case reply of
        Right (answer, from) | answer == message -> forM_ (sourceOf from) record
        Right _ -> pure ()
        Left _ -> threadDelay 10000
    record source = atomicModifyIORef' replies (\set -> (Set.insert source set, ()))
    sourceOf (SockAddrInet p a) = Just (IPv4 (fromHostAddress a), fromIntegral p)
    sourceOf (SockAddrInet6 p _ a _) = Just (IPv6 (fromHostAddress6 a), fromIntegral p)
    sourceOf _ = Nothing
