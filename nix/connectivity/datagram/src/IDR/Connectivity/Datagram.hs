-- Carry the UDP datagrams between the kernel's sockets and a transport of the
-- caller's, over a TUN device that already exists in the network namespace.
--
-- The contents of a datagram are its source port and destination port, two
-- bytes each in network order, followed by the UDP payload.
module IDR.Connectivity.Datagram (Tunnel, Stats (..), withTunnel, inject, stats) where

import Control.Concurrent (yield)
import Control.Concurrent.Async (concurrently_, link, withAsync)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, retry, writeTVar)
import Control.Monad (forever, replicateM_, unless)
import Data.ByteString (ByteString)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IP (IP)
import Data.Word (Word64)
import Foreign.Marshal.Alloc (allocaBytes)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Connectivity.Datagram.Device (Device, receive, transmit, withDevice)
import IDR.Connectivity.Datagram.Packet (Datagram (..), decode, encode, largest)
import IDR.Connectivity.Datagram.Queue (Queue)
import IDR.Connectivity.Datagram.Queue qualified as Queue

data Tunnel = Tunnel
  { device :: !Device,
    queue :: !(TVar Queue),
    ignoredCount :: !(IORef Word64),
    rejectedCount :: !(IORef Word64),
    undeliveredCount :: !(IORef Word64)
  }

-- The counters start at zero with each 'withTunnel'.
data Stats = Stats
  { -- Datagrams that wait for the callback.
    queued :: !Int,
    -- The memory they are accounted for, of at most 4 MiB.
    queuedBytes :: !Int,
    -- The age of the oldest one, or of the one that the callback is sending.
    oldestSeconds :: !Double,
    -- Datagrams from the kernel that the full queue refused.
    dropped :: !Word64,
    -- Packets from the kernel other than whole, valid UDP datagrams.
    ignored :: !Word64,
    -- Malformed or oversized datagrams given to 'inject'.
    rejected :: !Word64,
    -- Datagrams given to 'inject' that the kernel refused.
    undelivered :: !Word64
  }
  deriving (Eq, Show)

-- Attach to the persistent TUN device of this name and give the callback the
-- monotonic arrival time in nanoseconds, source, destination and contents
-- of each UDP datagram routed to it.
--
-- One thread runs the callback for all peers. While it waits, such as for its
-- socket to become writable, datagrams queue fairly by peer and by port pair.
-- An exception from it, or the loss of the device, ends the action.
withTunnel :: String -> (Word64 -> IP -> IP -> ByteString -> IO ()) -> (Tunnel -> IO a) -> IO a
withTunnel name send use = withDevice name $ \device -> do
  tunnel <- Tunnel device <$> newTVarIO Queue.empty <*> newIORef 0 <*> newIORef 0 <*> newIORef 0
  withAsync (concurrently_ (collect tunnel) (dispatch tunnel send)) $ \pump -> do
    link pump
    use tunnel

-- Let the other loop run after a batch, also on a single capability.
inBatches :: IO () -> IO ()
inBatches step = forever (replicateM_ 64 step >> yield)

collect :: Tunnel -> IO ()
collect tunnel = allocaBytes largest $ \buffer -> inBatches $ do
  size <- receive tunnel.device buffer largest
  decode buffer size >>= \case
    Nothing -> increment tunnel.ignoredCount
    Just datagram -> do
      now <- getMonotonicTimeNSec
      atomically (modifyTVar' tunnel.queue (Queue.offer now datagram))

dispatch :: Tunnel -> (Word64 -> IP -> IP -> ByteString -> IO ()) -> IO ()
dispatch tunnel send = inBatches $ do
  (arrived, Datagram source destination contents) <- atomically $ do
    waiting <- Queue.next <$> readTVar tunnel.queue
    maybe retry (\(datagram, rest) -> datagram <$ writeTVar tunnel.queue rest) waiting
  send arrived source destination contents
  atomically (modifyTVar' tunnel.queue Queue.sent)

increment :: IORef Word64 -> IO ()
increment counter = atomicModifyIORef' counter (\n -> (n + 1, ()))

-- Hand a datagram to the kernel as received from the first address for the
-- second. Safe from several threads. A datagram that cannot be delivered is
-- counted, not reported.
inject :: Tunnel -> IP -> IP -> ByteString -> IO ()
inject tunnel source destination contents = case encode (Datagram source destination contents) of
  Nothing -> increment tunnel.rejectedCount
  Just packet -> do
    delivered <- transmit tunnel.device packet
    unless delivered (increment tunnel.undeliveredCount)

stats :: Tunnel -> IO Stats
stats tunnel = do
  q <- readTVarIO tunnel.queue
  now <- getMonotonicTimeNSec
  Stats q.count q.used (maybe 0 (\t -> fromIntegral (now - t) / 1e9) (Queue.oldest q)) q.dropped
    <$> readIORef tunnel.ignoredCount
    <*> readIORef tunnel.rejectedCount
    <*> readIORef tunnel.undeliveredCount
