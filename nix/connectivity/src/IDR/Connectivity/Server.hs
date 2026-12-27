{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Server
  ( Transport,
    Origin (..),
    RelayInfo (..),
    Demand (..),
    withTransport,
    sendFrom,
    updates,
    serve,
    requireRelay,
    localAddresses,
    networkChanged,
    recheckMapping,
    state,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, mapConcurrently_, race, race_, wait, withAsync)
import Control.Concurrent.STM
import Control.Exception (bracket, bracketOnError, bracket_, fromException, throwIO)
import Control.Monad (forM_, forever, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.IORef
import Data.IP (IP (..), fromHostAddress, fromHostAddress6, toHostAddress, toHostAddress6)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Unique (hashUnique, newUnique)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import IDR.Common.File (readRegularFile)
import IDR.Common.Log (logLine, trySync)
import IDR.Connectivity.Check qualified as Check
import IDR.Connectivity.Local (LocalNetwork, addressOK, publicAddress, unknownNetwork)
import IDR.Connectivity.Rendezvous qualified as Nats
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Turn qualified as Turn
import IDR.Connectivity.Types
import Network.Socket
import Network.Socket.ByteString (sendAllTo, sendMsg)
import System.Random (randomRIO)
import System.Timeout (timeout)
import UnliftIO.Async (pooledForConcurrentlyN)

data Origin = UDP Contact | ViaTurn Lease Contact | Broker ByteString deriving (Eq, Ord, Show)

data RelayInfo = RelayInfo
  { lease :: Lease,
    name :: Text,
    transport :: Contact,
    allocated :: Contact,
    mode :: Turn.Mode,
    overhead :: Int,
    budget :: Maybe Int
  }
  deriving (Eq, Show)

-- A missing demand releases the allocation. Empty channels still request
-- an address to announce while waiting for the other end.
data Demand = Demand
  { desired :: Set Contact,
    secure :: Bool,
    revision :: Int,
    attempt :: Int
  }
  deriving (Eq)

data Transport = Transport
  { sockets :: Map Bool Socket,
    counts :: TVar (Int, Int),
    resolved :: TVar (Map Bool (Text, [Candidate])),
    exposed :: TVar (Maybe RelayInfo),
    demand :: TVar (Maybe Demand),
    channels :: TVar (Map Contact (Lease, Turn.Channel)),
    outbound :: TBQueue (ByteString, ByteString),
    discovery :: TVar (Map Contact (TBQueue ByteString)),
    updated :: TMVar (),
    recheck :: TVar Int,
    epoch :: TVar Int,
    broker :: TVar (Maybe Text, String)
  }

withTransport :: Config -> (Transport -> IO a) -> IO a
withTransport cfg use = bracket (open False) close $ \s4 -> bracket (open True) close $ \s6 -> do
  -- Both wildcard addresses are published as soon as an uplink appears.
  -- A port conflict on one family must not advertise another process.
  let sockets = M.fromList [(False, s4), (True, s6)]
  ( Transport sockets
      <$> newTVarIO (0, 0)
      <*> newTVarIO M.empty
      <*> newTVarIO Nothing
      <*> newTVarIO Nothing
      <*> newTVarIO M.empty
      <*> newTBQueueIO 256
      <*> newTVarIO M.empty
      <*> newEmptyTMVarIO
      <*> newTVarIO 0
      <*> newTVarIO 0
      <*> newTVarIO (Nothing, "disabled")
    )
    >>= use
  where
    open v6 = bracketOnError (socket (if v6 then AF_INET6 else AF_INET) Datagram defaultProtocol) close $ \s -> do
      when v6 (setSocketOption s IPv6Only 1)
      setSocketOption s (if v6 then RecvIPv6PktInfo else RecvIPv4PktInfo) 1
      setSocketOption s RecvBuffer (4 * 1024 * 1024)
      let port = fromIntegral cfg.listenPort
      bind s (if v6 then SockAddrInet6 port 0 (0, 0, 0, 0) 0 else SockAddrInet port 0)
      pure s

set :: (Eq a) => Transport -> TVar a -> a -> STM ()
set t var new = do
  old <- readTVar var
  when (old /= new) $ writeTVar var new >> void (tryPutTMVar t.updated ())

updates :: Transport -> STM ()
updates t = takeTMVar t.updated

state :: Transport -> STM (Map Bool (Text, [Candidate]), Maybe RelayInfo, Set Contact, (Maybe Text, String))
state t = (,,,) <$> readTVar t.resolved <*> readTVar t.exposed <*> (M.keysSet <$> readTVar t.channels) <*> readTVar t.broker

-- Reading and sending packet info for every shared datagram costs
-- throughput. A family with one local address needs no source selection.
localAddresses :: Transport -> [IP] -> IO ()
localAddresses t ips = do
  let count v6 = length (filter ((== v6) . isV6) ips)
  atomically (writeTVar t.counts (count False, count True))

networkChanged :: Transport -> IO ()
networkChanged t = atomically (modifyTVar' t.epoch (+ 1))

-- A gateway can change its public address without a local netlink
-- notification. All overdue peers share one rediscovery request.
recheckMapping :: Transport -> IO ()
recheckMapping t = atomically (modifyTVar' t.recheck (+ 1))

requireRelay :: Transport -> Maybe Demand -> IO ()
requireRelay t wanted = atomically $ do
  prior <- readTVar t.demand
  when (prior /= wanted) $ writeTVar t.demand wanted

offer :: TBQueue a -> a -> STM Bool
offer q x = do
  full <- isFullTBQueue q
  unless full (writeTBQueue q x)
  pure (not full)

-- A peer checks the address it contacted. The kernel's preferred source
-- can be another address of the same interface.
sendFrom :: Transport -> Maybe IP -> Origin -> ByteString -> IO Bool
sendFrom t local origin bytes = case origin of
  Broker dest -> atomically (offer t.outbound (dest, bytes))
  ViaTurn lease target -> do
    table <- readTVarIO t.channels
    case M.lookup target table of
      Just (current, channel) | current == lease -> do
        sent <- either (const False) id <$> trySync (Turn.send channel bytes)
        -- Retry a lost channel independently, without disturbing the
        -- users of the other channels or rebinding on a queue drop.
        unless sent $ atomically $ do
          live <- readTVar t.channels
          forM_ (M.lookup target live) $ \(_, c) -> do
            valid <- Turn.channelBound c
            unless valid (writeTVar t.channels (M.delete target live))
        pure sent
      _ -> pure False
  UDP target -> case M.lookup (isV6 target.address) t.sockets of
    Nothing -> pure False
    Just s ->
      either (const False) (const True)
        <$> trySync
          ( case local of
              Nothing -> sendAllTo s bytes (socketAddress target)
              Just ip -> void (sendMsg s (socketAddress target) [bytes] [packetInfo ip] mempty)
          )
  where
    packetInfo (IPv4 a) = encodeCmsg (IPv4PktInfo 0 (toHostAddress a) 0)
    packetInfo (IPv6 a) = encodeCmsg (IPv6PktInfo 0 (toHostAddress6 a))

serve :: Config -> Check.Credentials -> Transport -> T.Telemetry -> (Origin -> Maybe IP -> ByteString -> IO ()) -> IO ()
serve cfg keys t metrics receive =
  concurrently_ (mapConcurrently_ listenOnSocket (M.toList t.sockets)) $
    concurrently_ (unless (null cfg.turn) turn) $
      unless (null cfg.stun && null cfg.nats) (restart (concurrently_ stun nats))
  where
    net = unknownNetwork cfg
    -- A queued check must not retain a 64 KiB receive buffer. Each
    -- socket copies only the bytes received out of its own buffer.
    listenOnSocket (v6, s) = allocaBytes 65535 $ \buffer -> forever $ do
      count <- (if v6 then snd else fst) <$> readTVarIO t.counts
      (addr, size, info) <-
        if count /= 1
          then do
            (addr, size, info, _) <- recvBufMsg s [(buffer, 65535)] 128 mempty
            pure (addr, size, info)
          else do
            (size, addr) <- recvBufFrom s buffer 65535
            pure (addr, size, [])
      forM_ (contact addr) $ \source -> do
        bytes <- B.packCStringLen (castPtr buffer, size)
        current <- readTVarIO t.discovery
        case M.lookup source current of
          Just q -> void (atomically (offer q bytes))
          Nothing -> receive (UDP source) (destination source info) bytes
    destination source info = case source.address of
      IPv4 _ -> do
        IPv4PktInfo _ local _ <- lookupCmsg CmsgIdIPv4PktInfo info >>= decodeCmsg
        pure (IPv4 (fromHostAddress local))
      IPv6 _ -> do
        IPv6PktInfo _ local <- lookupCmsg CmsgIdIPv6PktInfo info >>= decodeCmsg
        pure (IPv6 (fromHostAddress6 local))
    restart action = forever $ do
      start <- readTVarIO t.epoch
      let change = atomically $ do
            current <- readTVar t.epoch
            check (current /= start)
      race_ change (action >> atomically retry)
      atomically $ do
        set t t.resolved M.empty
        unless (null cfg.nats) (brokerStatus Nothing "backoff")
    brokerStatus name status = when (status == "connected" || status == "backoff") $ do
      -- Introductions are time bound. A reconnect starts a fresh round,
      -- without first sending the last network's stale offers.
      when (status /= "connected") (void (flushTBQueue t.outbound))
      set t t.broker (if status == "connected" then name else Nothing, status)
    nats = do
      let host (NatsServer name domain group ca port password previous) =
            (Nats.Server domain port group ca password (Just previous) False, atomically . brokerStatus (Just name))
          topics = Check.subject keys (Right (Check.localIdentity keys)) : map (Check.subject keys . Left) (M.keys cfg.publish)
      Nats.runServers (map host cfg.nats) (pure topics) t.outbound (\topic -> receive (Broker topic) Nothing)
    -- A working IPv4 mapping says nothing about IPv6, and vice versa.
    -- Both searches wake on the same recheck request.
    stun = unless (null cfg.stun) $ mapConcurrently_ startFamily [False, True]
    startFamily v6 = do
      atomically (readTVar t.counts >>= check . (> 0) . (if v6 then snd else fst))
      discover v6 (0 :: Int) cfg.stun
    publish v6 entry = atomically $ do
      before <- readTVar t.resolved
      set t t.resolved (M.alter (const entry) v6 before)
    discover v6 misses servers = do
      startCheck <- readTVarIO t.recheck
      locate v6 Nothing servers >>= \case
        Nothing -> do
          let delay = min 60000000 (3000000 * 2 ^ min misses 5)
          when (misses >= 2) (publish v6 Nothing)
          threadDelay =<< randomRIO (div delay 2, delay)
          discover v6 (min 5 (misses + 1)) cfg.stun
        Just (active, entry) -> do
          publish v6 (Just entry)
          threadDelay 5000000
          waitFor <- randomRIO (40000000, 55000000)
          void (timeout waitFor (atomically (readTVar t.recheck >>= check . (/= startCheck))))
          discover v6 0 active
    locate _ private [] = pure private
    locate v6 private servers@(server : rest) = do
      result <- trySync $ T.operation metrics T.Discovery [] (complete . not . null) $ \span' -> do
        hosts <- T.stage span' T.Resolve (complete . not . null) (const (addresses net (Just v6) server.domain))
        fmap concat $ pooledForConcurrentlyN 2 hosts $ \ip -> do
          let binding mode port = do
                let target = Contact ip port
                    host = Turn.Server (C.pack server.domain) server.caFile Nothing
                q <- newTBQueueIO 64
                let start = atomically (modifyTVar' t.discovery (M.insert target q))
                    stop = atomically (modifyTVar' t.discovery (M.delete target))
                    transmit body = sendFrom t Nothing (UDP target) body >>= flip unless (fail "Cannot send STUN request")
                answer <-
                  trySync $
                    bracket_ start stop $
                      Turn.discover host mode (socketAddress target) transmit (atomically (readTBQueue q))
                pure $ case either (const Nothing) contact answer of
                  Just c | c.port /= 0 && addressOK net c.address -> Just c
                  _ -> Nothing
          result <- T.stage span' T.Discover (complete . isJust) $ \_ -> do
            let fallback = maybe (pure Nothing) (binding Turn.DTLS) server.tlsPort
            binding Turn.UDP server.port >>= maybe fallback (pure . Just)
          pure [Candidate Mapped c | Just c <- [result]]
      case result of
        Right mappings@(_ : _) -> do
          -- A server inside the outer NAT cannot tell us its public
          -- mapping. Keep the first private result if no server can.
          let found = Just (servers, (server.name, mappings))
          if any (publicAddress net . (.destination.address)) mappings
            then pure found
            else locate v6 (private <|> found) rest
        _ -> locate v6 private rest
    turn = search cfg.turn
    search [] = do
      threadDelay =<< randomRIO (3000000, 8000000)
      search cfg.turn
    search (server : rest) = do
      wanted <- atomically (readTVar t.demand >>= maybe retry pure)
      -- A change in what to try next must not tear down a healthy
      -- allocation when a quarantine expires.
      let changed = atomically $ do
            d <- readTVar t.demand
            check (fmap (.revision) d /= Just wanted.revision)
            pure d
      race changed (allocations server wanted) >>= \case
        Left Nothing -> search cfg.turn
        Left (Just _) -> search (if null rest then cfg.turn else rest)
        Right held -> search (if held && null rest then cfg.turn else rest)
    allocations server wanted = do
      ips <- either (const []) id <$> trySync (addresses net Nothing server.domain)
      let files = [server.password, server.previous]
          host = Turn.Server (C.pack server.domain) server.caFile (TE.encodeUtf8 <$> server.realm)
      credentials <- nub . mapMaybe (either (const Nothing) (Just . B.dropWhileEnd (\x -> x == 13 || x == 10))) <$> mapM (trySync . readRegularFile) files
      let modes = if wanted.secure then [Turn.DTLS, Turn.TLS] else [Turn.UDP, Turn.DTLS, Turn.TLS]
          choices = take (length modes) (drop (mod wanted.attempt (length modes)) (cycle modes))
          passwords = [(TE.encodeUtf8 user, p) | p <- credentials, not (B.null p), user <- toList server.usernames]
          dial [] = pure False
          dial ((mode, ip) : rest) = do
            established <- newIORef False
            let target = Contact ip (if mode == Turn.UDP then server.port else server.tlsPort)
                tryPasswords [] = pure ()
                tryPasswords ((username, password) : remaining) = do
                  result <- trySync $ withAllocation metrics host target mode username password $ \allocation -> do
                    addr <- maybe (fail "Missing relay address") pure (contact (Turn.relayAddress allocation))
                    unless (addressOK net addr.address) (fail "Invalid TURN relay address")
                    lease <- Lease . hashUnique <$> newUnique
                    epoch <- readTVarIO t.epoch
                    let report = do
                          mtu <- Turn.pathMTU allocation
                          let extra = maybe 4 (subtract 4) (Turn.overhead mode)
                              base = if isV6 ip then 80 else 60
                              budget = case mode of
                                Turn.TLS -> Nothing
                                _ -> Just (max 1280 (min 1500 (fromMaybe 1500 mtu) - base - extra))
                          atomically (set t t.exposed (Just (RelayInfo lease server.name target addr mode extra budget)))
                        verify prior = do
                          -- Linux can learn a smaller route MTU while the
                          -- allocation is in use on the same uplink.
                          change <- timeout 20000000 $ atomically $ do
                            value <- readTVar t.epoch
                            check (value /= prior)
                            pure value
                          forM_ change $ \_ -> do
                            refreshed <- timeout 3000000 (Turn.refreshNow allocation)
                            unless (isJust refreshed) (throwIO Turn.TimedOut)
                          report
                          verify (fromMaybe prior change)
                        up = writeIORef established True >> T.allocations metrics 1 >> T.relayMode metrics (Just (carrier mode)) >> report
                        down = do
                          atomically $ writeTVar t.channels M.empty >> set t t.exposed Nothing
                          T.allocations metrics 0
                          T.relayMode metrics Nothing
                        deliver = forever $ do
                          (source, packet) <- Turn.receive allocation
                          forM_ (contact source) $ \from -> receive (ViaTurn lease from) Nothing packet
                    bracket_ up down (concurrently_ (verify epoch) (concurrently_ (manageChannels t lease allocation addr) deliver))
                  case result of
                    Left e | fromException e == Just Turn.Unauthorized -> tryPasswords remaining
                    Left _ -> do
                      lost <- readIORef established
                      logLine ((if lost then "TURN lease ended over " else "TURN allocation unavailable over ") ++ show mode)
                    Right () -> pure ()
            tryPasswords passwords
            ready <- readIORef established
            if ready then pure True else dial rest
      dial [(mode, ip) | mode <- choices, ip <- ips]

complete :: Bool -> T.Outcome
complete True = T.Succeeded
complete False = T.Failed T.TimedOut

carrier :: Turn.Mode -> T.RelayMode
carrier Turn.UDP = T.OverUdp
carrier Turn.DTLS = T.OverDtls
carrier Turn.TLS = T.OverTls

addresses :: LocalNetwork -> Maybe Bool -> String -> IO [IP]
addresses net family domain = do
  let af = case family of
        Just True -> AF_INET6
        Just False -> AF_INET
        Nothing -> AF_UNSPEC
      get = getAddrInfo (Just defaultHints {addrFamily = af, addrSocketType = Datagram}) (Just domain) Nothing
  candidates <- fromMaybe [] <$> timeout 5000000 get
  let ips = nubOrd [c.address | a <- candidates, Just c <- [contact (addrAddress a)], addressOK net c.address]
  pure (take 2 (filter isV6 ips) ++ take 2 (filter (not . isV6) ips))

-- Finish the allocation span before the lease starts. A lease can last
-- days, and a failed refresh must wake the owner to request a new one.
withAllocation :: T.Telemetry -> Turn.Server -> Contact -> Turn.Mode -> ByteString -> ByteString -> (Turn.Allocation -> IO ()) -> IO ()
withAllocation metrics server target mode user password run = do
  ready <- newEmptyTMVarIO
  let allocate = Turn.withAllocation server mode (socketAddress target) (Turn.Username user) (Turn.Password password) $ \lease -> do
        atomically (putTMVar ready ())
        run lease
  withAsync allocate $ \worker -> do
    let outcome = either (T.Failed . failure) (const T.Succeeded)
        path = T.Path T.Relay (if isV6 target.address then T.IPv6 else T.IPv4)
    result <- T.operation metrics T.Establishment [T.Carrier (carrier mode)] outcome $ \span' ->
      T.attempt span' path outcome $ \attempt ->
        T.stage attempt T.Allocate outcome $ \_ ->
          trySync (atomically (takeTMVar ready) `race_` wait worker)
    either throwIO pure result
    wait worker
  where
    failure e = case fromException e of
      Just Turn.Unauthorized -> T.Authentication
      Just Turn.TimedOut -> T.TimedOut
      Just (Turn.Refused 486) -> T.Quota
      Just (Turn.Untrusted _) -> T.Tls
      _ -> T.Unreachable

manageChannels :: Transport -> Lease -> Turn.Allocation -> Contact -> IO ()
manageChannels t lease allocation addr = loop initial
  where
    initial = 500000
    -- A lease of the other family may still be advertised during failover.
    compatible c = isV6 c.address == isV6 addr.address
    target = maybe S.empty (S.filter compatible . (.desired)) <$> readTVar t.demand
    loop delay = do
      (old, needed) <- atomically $ do
        old <- readTVar t.channels
        needed <- target
        check (M.keysSet old /= needed)
        pure (old, needed)
      let retired = M.withoutKeys old needed
          pending = S.toList (needed S.\\ M.keysSet old)
      atomically (modifyTVar' t.channels (`M.restrictKeys` needed))
      mapM_ (Turn.releaseChannel . snd) retired
      results <- pooledForConcurrentlyN 4 pending $ \peer -> do
        result <- trySync (Turn.bindChannel allocation (socketAddress peer))
        forM_ result $ \channel -> atomically $ do
          modifyTVar' t.channels (M.insert peer (lease, channel))
          void (tryPutTMVar t.updated ())
        pure (isRight result)
      if and results
        then loop initial
        else do
          -- A server may deny channels to another provider's addresses.
          -- A new peer or a new advertised address should not have to wait.
          changed <- timeout delay (atomically (target >>= check . (/= needed)))
          loop (if isJust changed then initial else min 30000000 (2 * delay))
