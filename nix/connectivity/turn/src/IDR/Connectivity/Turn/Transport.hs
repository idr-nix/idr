-- | A connection of its own to the TURN server, over which whole frames go:
-- STUN messages and ChannelData.
module IDR.Connectivity.Turn.Transport
  ( Transport (..),
    withTransport,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.STM
import Control.Exception (bracket, handle, throwIO)
import Control.Monad (forever, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Foreign.C (CChar)
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrBytes, withForeignPtr)
import Foreign.Ptr (castPtr)
import IDR.Connectivity.Turn.Message (padding, splitFrames)
import IDR.Connectivity.Turn.Secure qualified as Secure
import IDR.Connectivity.Turn.Types (Mode (..), Server, TurnError (..))
import Network.Socket
import Network.Socket.ByteString qualified as Socket
import System.Timeout (timeout)

data Transport = Transport
  { -- | Sends a request.
    request :: ByteString -> IO (),
    -- | Sends a datagram's frame, or drops it when it cannot go at once.
    content :: ByteString -> IO Bool,
    -- | Waits for the next frames. For one thread.
    frames :: IO [ByteString],
    -- | Whether requests need no retransmission.
    reliable :: Bool,
    mtu :: IO (Maybe Int),
    -- | After this, a network error loses datagrams and no longer ends the
    -- connection: the path may return before the server gives up on it.
    settled :: IO ()
  }

withTransport :: Server -> Mode -> SockAddr -> (Transport -> IO a) -> IO a
withTransport server mode address action = case mode of
  UDP -> withDatagrams address $ \send receive settled mtu ->
    action Transport {request = void . send, content = send, frames = pure <$> receive, reliable = False, settled, mtu}
  DTLS -> withDatagrams address $ \send receive settled mtu ->
    bracket (withinHandshake (Secure.connect Secure.Datagrams server (void . send) receive)) (\session -> mapM_ send =<< Secure.finish session) $ \session -> do
      let sealed frame = and <$> (mapM send =<< Secure.encrypt session frame)
          opened = do
            (contents, pending) <- Secure.decrypt session =<< receive
            when pending $ void (sealed BS.empty)
            pure contents
      action Transport {request = void . sealed, content = sealed, frames = opened, reliable = False, settled, mtu}
  TLS -> withStream server address action

-- | The user's traffic waits in our queue, where it is bounded and dropped,
-- rather than in the kernel's send buffer, which grows to megabytes.
withStream :: Server -> SockAddr -> (Transport -> IO a) -> IO a
withStream server address action = withSocket address Stream $ \socket' -> do
  setSocketOption socket' NoDelay 1
  setSocketOption socket' tcpNotSentLowWater 65536
  buffer <- mallocForeignPtrBytes chunk
  let receive = unreachable $ receiveInto socket' buffer chunk
      send = unreachable . Socket.sendAll socket'
  session <- withinHandshake (Secure.connect Secure.Stream server send receive)
  queue <- newTBQueueIO 64
  partial <- newIORef BS.empty
  let writer = forever $ do
        waiting <- atomically $ (:) <$> readTBQueue queue <*> flushTBQueue queue
        mapM_ send =<< Secure.encrypt session (BS.concat waiting)
      offer frame =
        atomically $
          isFullTBQueue queue >>= \case
            True -> pure False
            False -> True <$ writeTBQueue queue frame
      opened = do
        input <- receive
        when (BS.null input) $ throwIO Lost
        (contents, pending) <- Secure.decrypt session input
        when pending $ void (offer BS.empty)
        held <- readIORef partial
        case splitFrames (BS.concat (held : contents)) of
          Nothing -> throwIO (Unexpected "data in the server's stream")
          Just (whole, rest) -> whole <$ writeIORef partial rest
      padded frame = frame <> BS.replicate (padding (BS.length frame)) 0
  either id id
    <$> race writer (action Transport {request = atomically . writeTBQueue queue, content = offer . padded, frames = opened, reliable = True, settled = pure (), mtu = pure Nothing})
  where
    chunk = 17 * 1024
    tcpNotSentLowWater = SockOpt 6 25

-- | Hands over a way to send, whether the kernel took the datagram, one to
-- receive, and one to settle.
withDatagrams :: SockAddr -> ((ByteString -> IO Bool) -> IO ByteString -> IO () -> IO (Maybe Int) -> IO a) -> IO a
withDatagrams address action = withSocket address Datagram $ \socket' -> do
  buffer <- mallocForeignPtrBytes largest
  isSettled <- newIORef False
  let tolerate failed = handle $ \e ->
        readIORef isSettled >>= \case
          True -> failed
          False -> throwIO (Unreachable e)
      send datagram = tolerate (pure False) (True <$ Socket.send socket' datagram)
      receive = tolerate (threadDelay 100000 >> receive) (receiveInto socket' buffer largest)
      -- IP_MTU and IPV6_MTU report the route of this connected socket.
      option = case address of SockAddrInet6 {} -> SockOpt 41 24; _ -> SockOpt 0 14
      mtu = handle (\(_ :: IOError) -> pure Nothing) (Just <$> getSocketOption socket' option)
  action send receive (atomicModifyIORef' isSettled (const (True, ()))) mtu
  where
    largest = 65535

withSocket :: SockAddr -> SocketType -> (Socket -> IO a) -> IO a
withSocket address type' action = bracket (unreachable (socket family type' defaultProtocol)) close $ \socket' -> do
  timeout connectLimit (unreachable (connect socket' address)) >>= maybe (throwIO TimedOut) pure
  action socket'
  where
    family = case address of
      SockAddrInet {} -> AF_INET
      SockAddrInet6 {} -> AF_INET6
      SockAddrUnix {} -> AF_UNIX

receiveInto :: Socket -> ForeignPtr CChar -> Int -> IO ByteString
receiveInto socket' buffer size = withForeignPtr buffer $ \pointer -> do
  received <- recvBuf socket' (castPtr pointer) size
  BS.packCStringLen (pointer, received)

unreachable :: IO a -> IO a
unreachable = handle (throwIO . Unreachable)

connectLimit :: Int
connectLimit = 10 * 1000000

withinHandshake :: IO a -> IO a
withinHandshake action = timeout connectLimit action >>= maybe (throwIO TimedOut) pure
