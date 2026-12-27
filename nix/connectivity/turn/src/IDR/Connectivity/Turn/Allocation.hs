-- | A relay address on a TURN server and channels from it to peers.
module IDR.Connectivity.Turn.Allocation
  ( Allocation,
    Channel,
    withAllocation,
    refreshNow,
    pathMTU,
    relayAddress,
    bindChannel,
    channelBound,
    releaseChannel,
    send,
    receive,
    overhead,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently_, race)
import Control.Concurrent.STM
import Control.Exception (bracket_, catch, finally, throwIO, try)
import Control.Monad (forM_, forever, unless, void, when)
import Crypto.Random (getRandomBytes)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import IDR.Connectivity.Turn.Message
import IDR.Connectivity.Turn.Transport
import IDR.Connectivity.Turn.Types
import MAlonzo.Code.IDR.Connectivity.Turn.Foreign qualified as Kernel
import Network.Socket (PortNumber, SockAddr (..), hostAddressToTuple)
import System.Clock (Clock (Boottime), getTime, sec)
import System.Timeout (timeout)

-- | Seconds of the monotonic clock.
type Time = Integer

data Allocation = Allocation
  { transport :: Transport,
    realm :: ByteString,
    username :: ByteString,
    key :: Key,
    nonce :: TVar ByteString,
    -- | The requests that wait for an answer, by their transaction.
    waiting :: TVar (Map ByteString (TMVar Message)),
    -- | The numbers that the server may hold, for peers that it may hold
    -- them for, by the kernel's rules.
    numbers :: TVar [Held],
    -- | The channels in use, by number.
    channels :: TVar (IntMap Use),
    inbound :: TBQueue (SockAddr, ByteString),
    ended :: TMVar TurnError,
    -- | Set before the caller sees the allocation.
    relay :: SockAddr
  }

data Use = Use
  { peer :: SockAddr,
    -- | When the server last confirmed the binding, or nothing yet.
    confirmed :: Maybe Time
  }

-- | A way to one peer through the relay.
data Channel = Channel
  { allocation :: Allocation,
    number :: Int,
    peer :: SockAddr
  }

-- | Runs the action with an allocation of a relay address, over a
-- connection of its own, and deletes the allocation after it. The allocation
-- and its channels are kept alive meanwhile. If the allocation ends early, the
-- action is cancelled and the reason thrown.
withAllocation :: Server -> Mode -> SockAddr -> Username -> Password -> (Allocation -> IO a) -> IO a
withAllocation server mode address (Username username) (Password password) action = do
  when (BS.length username > 508) $ throwIO (Unexpected "length of the user name")
  withTransport server mode address $ \transport -> do
    nonce <- newTVarIO BS.empty
    waiting <- newTVarIO Map.empty
    numbers <- newTVarIO []
    channels <- newTVarIO IntMap.empty
    inbound <- newTBQueueIO 1024
    ended <- newEmptyTMVarIO
    let realm = fromMaybe server.domain server.realm
        pending = Allocation {transport, realm, username, key = longTermKey username realm password, nonce, waiting, numbers, channels, inbound, ended, relay = SockAddrInet6 0 0 (0, 0, 0, 0) 0}
        end reason = atomically $ writeTVar channels IntMap.empty >> void (tryPutTMVar ended reason)
        reader = forever (mapM_ (dispatch pending) =<< transport.frames) `catch` \e -> end e >> throwIO e
        user = do
          (relay, lifetime) <- allocate pending
          transport.settled
          let allocated = pending {relay}
          either id id <$> race (maintain allocated lifetime) (action allocated) `finally` delete allocated
    (either id id <$> race reader user) `finally` end Lost

-- Requests --------------------------------------------------------------------

-- | A request's answer, once one is valid.
exchange :: Allocation -> (ByteString -> ByteString) -> (Message -> Bool) -> IO Message
exchange a message valid = do
  transaction <- getRandomBytes 12
  slot <- newEmptyTMVarIO
  let attempt [] = throwIO TimedOut
      attempt (wait : later) = a.transport.request (message transaction) >> timeout wait answer >>= maybe (attempt later) pure
      answer = atomically ((Right <$> takeTMVar slot) `orElse` (Left <$> readTMVar a.ended)) >>= either throwIO (\m -> if valid m then pure m else answer)
  bracket_
    (atomically $ modifyTVar' a.waiting (Map.insert transaction slot))
    (atomically $ modifyTVar' a.waiting (Map.delete transaction))
    -- Writing to a full stream can block as well.
    (timeout answerLimit (attempt (if a.transport.reliable then [answerLimit] else retransmissions)) >>= maybe (throwIO TimedOut) pure)
  where
    answerLimit = 10 * 1000000

-- | An authenticated request. The server renews its nonce from time to time.
authenticated :: Allocation -> Method -> (ByteString -> [(Attribute, ByteString)]) -> IO Message
authenticated a method attributes = attempt (3 :: Int)
  where
    attempt tries = do
      nonce <- readTVarIO a.nonce
      let message transaction = encode (Just a.key) Request method transaction (attributes transaction ++ [(UserName, a.username), (Realm, a.realm), (Nonce, nonce)])
      answer <- exchange a message $ \m -> m.method == method && maybe (m.kind == Failure) (authentic a.key) m.integrity
      case (answer.kind, errorCode answer) of
        (Success, _) | not (unknownRequired answer) -> pure answer
        (Failure, Just 438) | tries > 0, Just renewed <- find Nonce answer -> atomically (writeTVar a.nonce renewed) >> attempt (tries - 1)
        (Failure, Just 401) -> throwIO Unauthorized
        (Failure, Just code) -> throwIO (Refused code)
        _ -> throwIO (Unexpected "answer from the server")

-- | The relay address and the allocation's lifetime in seconds.
allocate :: Allocation -> IO (SockAddr, Time)
allocate a =
  -- IDR relays use IPv6 even when reached over IPv4. An older server
  -- may reject the attribute itself. Omitting it requests IPv4.
  request [udp, (RequestedAddressFamily, word32 (2 `shiftL` 24))] `catch` \case
    Refused code | code `elem` [420, 440, 508] -> request [udp]
    e -> throwIO e
  where
    udp = (RequestedTransport, word32 (17 `shiftL` 24))
    request = allocateWith a

allocateWith :: Allocation -> [(Attribute, ByteString)] -> IO (SockAddr, Time)
allocateWith a wanted = do
  challenge <- exchange a (\transaction -> encode Nothing Request Allocate transaction wanted) $ \m -> m.method == Allocate
  case (challenge.kind, errorCode challenge, find Realm challenge, find Nonce challenge) of
    (Failure, Just 401, Just realm, Just nonce)
      | realm == a.realm -> atomically $ writeTVar a.nonce nonce
      | otherwise -> throwIO (Unexpected "realm of the server")
    (Failure, Just code, _, _) | code /= 401 -> throwIO (Refused code)
    _ -> throwIO (Unexpected "answer to a request without credentials")
  answer <- authenticated a Allocate (const wanted)
  case (findAddress XorRelayedAddress answer, findWord32 Lifetime answer) of
    (Just relay, Just lifetime) | Just _ <- peerKey relay -> pure (relay, fromIntegral lifetime)
    _ -> throwIO (Unexpected "relay address")

delete :: Allocation -> IO ()
delete a = void . timeout 1000000 $ void (authenticated a Refresh (const [(Lifetime, word32 0)])) `catch` \(_ :: TurnError) -> pure ()

-- An uplink change can strand a connected socket. Test that allocation
-- immediately, without interrupting it if it still works.
refreshNow :: Allocation -> IO ()
refreshNow a = void (authenticated a Refresh (const []))

pathMTU :: Allocation -> IO (Maybe Int)
pathMTU a = a.transport.mtu

-- Maintenance -----------------------------------------------------------------

-- | Keeps the allocation, its channels, and NATs' mappings of the connection,
-- which some forget after 30 seconds. A refused refresh shows at once that the
-- server no longer has the allocation, as after its restart.
maintain :: Allocation -> Time -> IO a
maintain a lifetime = now >>= pause lifetime
  where
    pause lasting answered = do
      threadDelay (fromInteger (max 1 (min 20 (lasting `div` 3))) * 1000000)
      refresh lasting answered
    refresh lasting answered = do
      result <- try (authenticated a Refresh (const []))
      time <- now
      case result of
        Right answer -> do
          rebind time
          pause (maybe lasting fromIntegral (findWord32 Lifetime answer)) time
        -- An outage may pass before the server gives up on the allocation,
        -- but a restarted server ignores the DTLS session that it lost.
        Left TimedOut | time - answered < 40 -> refresh lasting answered
        Left e -> throwIO e
    -- The permission for the peer's address, which a binding renews too, lasts
    -- 300 seconds.
    rebind time = do
      due <- IntMap.toList . IntMap.filter (maybe False (\at -> time - at >= 200) . (.confirmed)) <$> readTVarIO a.channels
      forM_ (batches due) $ \batch -> forConcurrently_ batch $ \(number, use) ->
        void (bind a use.peer) `catch` \case
          Refused _ -> forget a number use.peer
          _ -> pure ()
    batches [] = []
    batches xs = let (batch, rest) = splitAt 16 xs in batch : batches rest

now :: IO Time
now = fromIntegral . sec <$> getTime Boottime

-- Channels --------------------------------------------------------------------

relayAddress :: Allocation -> SockAddr
relayAddress a = a.relay

-- | A channel to the peer's relay address, or other address that the
-- server may relay to. A peer has one channel, which every call returns. Data
-- arrives from a peer once both sides have bound one to the other.
bindChannel :: Allocation -> SockAddr -> IO Channel
bindChannel a to = do
  peer <- maybe (throwIO (Unexpected "peer address")) pure (canonical to)
  used <- IntMap.toList . IntMap.filter (\use -> use.peer == peer && use.confirmed /= Nothing) <$> readTVarIO a.channels
  number <- case used of
    (number, _) : _ -> pure number
    [] -> bind a peer
  pure Channel {allocation = a, number, peer}

bind :: Allocation -> SockAddr -> IO Int
bind a peer = do
  time <- now
  number <- atomically $ do
    table <- readTVar a.numbers
    let next = case table of
          Held number _ _ : _ | number < lastNumber -> number + 1
          _ -> firstNumber
    -- The server holds a binding for 600 seconds, and its number may not go
    -- to another peer for 300 more.
    case Kernel.assign time (time + 900) (maybe 0 id (peerKey peer)) ([next .. lastNumber] ++ [firstNumber .. next - 1]) table of
      Nothing -> throwSTM (Unexpected "number of channels")
      Just (Assigned chosen renewed) -> do
        let number = fromInteger chosen
        writeTVar a.numbers renewed
        -- The server may send on the channel as soon as it has bound it.
        modifyTVar' a.channels (IntMap.insertWith (\_ old -> old) number Use {peer, confirmed = Nothing})
        pure number
  answer <- try $ authenticated a ChannelBind $ \transaction ->
    [(ChannelNumber, word32 (fromIntegral number `shiftL` 16)), (XorPeerAddress, maybe BS.empty id (addressValue transaction peer))]
  case answer of
    Right _ -> number <$ atomically (modifyTVar' a.channels (IntMap.adjust (\use -> use {confirmed = Just time}) number))
    Left e -> do
      atomically $ modifyTVar' a.channels (IntMap.update (\use -> if use.confirmed == Nothing then Nothing else Just use) number)
      throwIO (e :: TurnError)
  where
    firstNumber = 0x4000
    lastNumber = 0x4FFF

forget :: Allocation -> Int -> SockAddr -> IO ()
forget a number peer = atomically $ modifyTVar' a.channels (IntMap.update (\use -> if use.peer == peer then Nothing else Just use) number)

-- | Stops the use of the channel, also of other results of `bindChannel` for
-- the same peer. The server forgets it in time.
releaseChannel :: Channel -> IO ()
releaseChannel channel = forget channel.allocation channel.number channel.peer

-- | The server can refuse renewal of one channel while the allocation
-- and its other channels stay up.
channelBound :: Channel -> STM Bool
channelBound channel = boundIn channel <$> readTVar channel.allocation.channels

boundIn :: Channel -> IntMap Use -> Bool
boundIn channel channels = case IntMap.lookup channel.number channels of
  Just Use {peer, confirmed = Just _} -> peer == channel.peer
  _ -> False

-- | Sends a datagram to the channel's peer. False when it is dropped: the
-- kernel or the stream's queue does not take it, or the channel has ended.
send :: Channel -> ByteString -> IO Bool
send channel datagram = do
  channels <- readTVarIO channel.allocation.channels
  if boundIn channel channels && BS.length datagram <= 65535
    then channel.allocation.transport.content (channelFrame channel.number datagram)
    else pure False

-- | The next datagram from a peer with a channel, and the peer's address.
receive :: Allocation -> IO (SockAddr, ByteString)
receive a = atomically $ readTBQueue a.inbound `orElse` (throwSTM =<< readTMVar a.ended)

-- | How many bytes a datagram grows by between the peers' WireGuard or other
-- traffic and the packet's IP header, at most. TLS is a stream, which has no
-- such limit.
overhead :: Mode -> Maybe Int
overhead = \case
  UDP -> Just (udp + frame)
  DTLS -> Just (udp + record + frame)
  TLS -> Nothing
  where
    udp = 8
    frame = 4
    -- DTLS 1.2 with AES-GCM: a header, an explicit nonce and a tag.
    record = 13 + 8 + 16

-- | One form per address, as the peers' channels are found by it.
canonical :: SockAddr -> Maybe SockAddr
canonical = \case
  SockAddrInet port host | port /= 0, let (first, _, _, _) = hostAddressToTuple host, first > 0 && first < 224 -> Just (SockAddrInet port host)
  SockAddrInet6 port _ host _ | port /= 0 && routable host -> Just (SockAddrInet6 port 0 host 0)
  _ -> Nothing
  where
    routable = \case
      (0, 0, _, _) -> False
      _ -> True

peerKey :: SockAddr -> Maybe Integer
peerKey to =
  canonical to >>= \case
    SockAddrInet port host -> Just (pack port [host])
    SockAddrInet6 port _ (a, b, c, d) _ -> Just (pack port [a, b, c, d])
    _ -> Nothing
  where
    -- The leading one preserves the number of address words in the key.
    pack port words' = foldl (\n word -> (n `shiftL` 32) .|. fromIntegral word) 1 words' `shiftL` 16 .|. fromIntegral @PortNumber port

dispatch :: Allocation -> ByteString -> IO ()
dispatch a frame = case channelContent frame of
  Just (number, datagram) -> atomically $ do
    use <- IntMap.lookup number <$> readTVar a.channels
    forM_ use $ \Use {peer} -> deliver peer datagram
  Nothing -> forM_ (decode frame) $ \m -> case m.kind of
    Indication
      -- What a peer sends before the server has bound the channel to it.
      | m.method == Data,
        Just peer <- canonical =<< findAddress XorPeerAddress m,
        Just datagram <- find Payload m -> atomically $ do
          used <- readTVar a.channels
          when (any (\use -> use.peer == peer) used) $ deliver peer datagram
      | otherwise -> pure ()
    Request -> pure ()
    _ -> atomically $ do
      slot <- Map.lookup m.transaction <$> readTVar a.waiting
      forM_ slot (`tryPutTMVar` m)
  where
    deliver peer datagram = do
      full <- isFullTBQueue a.inbound
      unless full $ writeTBQueue a.inbound (peer, datagram)
