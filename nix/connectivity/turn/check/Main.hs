-- | Exercises idr-turn for its check. The arguments are a command, the
-- server's domain, its certificate authority's file or "system", its address
-- and, except to discover, a mode, a user name and the password's file.
module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently, forConcurrently, link, withAsync)
import Control.Concurrent.STM
import Control.Exception (try)
import Control.Monad (forM_, forever, replicateM, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (sort)
import Data.Map.Strict qualified as Map
import IDR.Connectivity.Turn
import Network.Socket
import Network.Socket.ByteString (recvFrom, sendTo)
import System.Environment (getArgs)
import System.IO (BufferMode (..), hSetBuffering, stdout)
import System.Timeout (timeout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  getArgs >>= \case
    command : domain : authority : host : arguments -> do
      let server = Server {domain = BC.pack domain, certificateAuthority = if authority == "system" then Nothing else Just authority, realm = Nothing}
      case (command, arguments) of
        ("discover", []) -> discoverShared server host
        (_, [mode', user, passwordFile]) -> do
          password <- BC.strip <$> BS.readFile passwordFile
          let mode = case mode' of
                "udp" -> UDP
                "dtls" -> DTLS
                _ -> TLS
          address <- resolve host (portOf mode)
          let allocated :: (Allocation -> IO a) -> IO a
              allocated = withAllocation server mode address (Username (BC.pack user)) (Password password)
          outcome <- try $ case command of
            "relay" -> relay mode allocated
            "hold" -> hold allocated
            "forbidden" -> allocated $ \a -> resolve "fd7e::2" 4000 >>= void . bindChannel a
            "quota" -> allocated $ \_ -> allocated $ \_ -> allocated $ \_ -> allocated $ \_ -> pure ()
            _ -> fail "unknown command"
          putStrLn (either (\e -> "failed: " ++ show (e :: TurnError)) (const "done") outcome)
        _ -> fail "arguments"
    _ -> fail "arguments"

portOf :: Mode -> PortNumber
portOf = \case
  UDP -> 3478
  _ -> 5349

resolve :: String -> PortNumber -> IO SockAddr
resolve host port =
  getAddrInfo (Just defaultHints {addrFlags = [AI_NUMERICHOST]}) (Just host) (Just (show port)) >>= \case
    info : _ -> pure (addrAddress info)
    [] -> fail "address"

-- | Discovers over both listeners at once, and twice, on one socket, which
-- hands each datagram to the discovery with its server address.
discoverShared :: Server -> String -> IO ()
discoverShared server host = do
  listeners <- mapM (\mode -> (mode,) <$> resolve host (portOf mode)) [UDP, DTLS]
  let family = case map snd listeners of
        SockAddrInet {} : _ -> AF_INET
        _ -> AF_INET6
  shared <- socket family Datagram defaultProtocol
  bind shared =<< resolve (if family == AF_INET then "0.0.0.0" else "::") 0
  port <- socketPort shared
  queues <- Map.fromList <$> mapM (\(_, address) -> (address,) <$> newTQueueIO) listeners
  let demultiplex = forever $ do
        (datagram, from) <- recvFrom shared 2048
        forM_ (Map.lookup from queues) $ \queue -> atomically $ writeTQueue queue datagram
  withAsync demultiplex $ \reader -> do
    link reader
    forM_ [1 :: Int, 2] $ \_ -> do
      mapped <- forConcurrently listeners $ \(mode, address) ->
        discover server mode address (\datagram -> void (sendTo shared datagram address)) (atomically (readTQueue (queues Map.! address)))
      forM_ mapped $ \address -> putStrLn ("mapped " ++ show address)
      unless (all ((== Just port) . portNumber) mapped) $ fail "port"
  where
    portNumber = \case
      SockAddrInet p _ -> Just p
      SockAddrInet6 p _ _ _ -> Just p
      SockAddrUnix _ -> Nothing

-- | One allocation reaches two others through channels and hears from both,
-- also with a datagram that fills an IPv6 packet of 1500 bytes to the server.
relay :: Mode -> ((Allocation -> IO ()) -> IO ()) -> IO ()
relay mode allocated = allocated $ \a -> allocated $ \b -> allocated $ \c -> do
  putStrLn ("relay " ++ show (relayAddress a))
  toB <- bindChannel a (relayAddress b)
  toC <- bindChannel a (relayAddress c)
  fromB <- bindChannel b (relayAddress a)
  fromC <- bindChannel c (relayAddress a)
  let full = maybe 9000 (\bytes -> 1500 - 40 - bytes) (overhead mode)
      contents = [BS.replicate size (fromIntegral size) | size <- [1, 2, 3, 4, 148, full]]
  forM_ contents $ \content -> do
    expect b (relayAddress a) content (send toB content)
    expect c (relayAddress a) content (send toC content)
  -- Both answer on their own channels to the one allocation.
  forM_ contents $ \content -> do
    _ <- concurrently (accepted (send fromB content)) (accepted (send fromC content))
    got <- timeout 5000000 (replicateM 2 (receive a))
    unless (fmap sort got == Just (sort [(relayAddress b, content), (relayAddress c, content)])) $ fail "answers"
  again <- bindChannel a (relayAddress b)
  expect b (relayAddress a) "again" (send again "again")
  releaseChannel toB
  live <- atomically $ mapM channelBound [toB, again, toC]
  unless (live == [False, False, True]) $ fail "channel release"
  released <- send again "released"
  when released $ fail "a released channel sends"
  rebound <- bindChannel a (relayAddress b)
  expect b (relayAddress a) "rebound" (send rebound "rebound")

expect :: Allocation -> SockAddr -> ByteString -> IO Bool -> IO ()
expect at from content sending = do
  accepted sending
  got <- timeout 5000000 (receive at)
  unless (got == Just (from, content)) $ fail ("expected " ++ show (BS.length content) ++ " bytes, got " ++ show (fmap (fmap BS.length) got))

accepted :: IO Bool -> IO ()
accepted sending = sending >>= \taken -> unless taken $ fail "dropped"

-- | Goes on sending from one allocation to another, and says which arrive.
hold :: ((Allocation -> IO ()) -> IO ()) -> IO ()
hold allocated = allocated $ \a -> allocated $ \b -> do
  channel <- bindChannel a (relayAddress b)
  _ <- bindChannel b (relayAddress a)
  withAsync (forever $ receive b >>= putStrLn . ("got " ++) . BC.unpack . snd) $ \listener -> do
    link listener
    forM_ [1 :: Int ..] $ \n -> send channel (BC.pack (show n)) >> threadDelay 500000
