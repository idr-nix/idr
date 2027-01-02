-- One tunnel for each etcd member. Its key is made here and stays in the
-- kernel, so replicas of one configuration differ, and a restart keeps the
-- session. Registering again renews the peer and finds the working address.
module Client (follow, Addresses, watch, readAddresses) where

import Control.Concurrent (newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Concurrent.Async (forConcurrently_, race_)
import Control.Concurrent.STM
import Control.Monad (forM_, forever, unless, void, when, (>=>))
import Crypto.Error (maybeCryptoError)
import Crypto.PubKey.Curve25519 qualified as X25519
import Crypto.Random (getRandomBytes)
import Data.Aeson (withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.IP (IP (..), IPv6, ipv4ToIPv6, toHostAddress6)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Device (Change (..), Device (..), Handshake, Peer (..))
import Device qualified
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (decodeJson)
import Metrics
import Network.Socket
import Network.Socket.ByteString (recvFrom, sendTo)
import Protocol
import Settings
import System.Directory (doesDirectoryExist)
import System.Exit (die)
import System.INotify qualified as N
import System.Random (randomRIO)
import System.Systemd.Daemon (notifyReady)
import System.Timeout (timeout)
import Text.Read (readMaybe)

directory, observations :: FilePath
directory = "/run/idr-connectivity"
observations = directory ++ "/peers.json"

type Addresses = Map Text [IP]

data Report = Report
  { stamp :: Maybe Handshake,
    -- When the handshake was first seen, in monotonic milliseconds.
    seen :: Integer,
    attempts :: Map String Integer
  }

follow :: Client -> [Socket] -> IO ()
follow settings sockets = do
  tunnels <- mapM prepare (zip (Map.toList settings.endpoints) sockets)
  void notifyReady
  addresses <- newTVarIO Map.empty
  resumed <- newTVarIO 0
  let monitor before = do
        now <- monotonicMs
        -- On resume a registration can have expired on the member even
        -- if neither end changed address. Wake all renewals together.
        when (now - before > 20000) (atomically (writeTVar resumed now))
        forM_ tunnels observe
        forM_ settings.metrics $ \path -> do
          rows <- concat <$> mapM (describeTunnel now) tunnels
          trySync (publish path rows) >>= either (logLine . describe) pure
        threadDelay 10000000
        monitor now
  race_ (watch addresses) $
    race_ (forConcurrently_ tunnels (keep addresses resumed)) (monotonicMs >>= monitor)

-- The active addresses of each server, the preferred one first. The last
-- ones stay when the file cannot be read.
watch :: TVar Addresses -> IO ()
watch addresses = forever $ N.withINotify $ \notify -> do
  changed <- newEmptyMVar
  let relevant = \case
        N.Created _ name -> name == "peers.json"
        N.MovedIn _ name _ -> name == "peers.json"
        _ -> True
  -- A controller restart replaces the directory. A watch on the old
  -- inode can no longer tell us about a change of address family.
  present <- doesDirectoryExist directory
  watching <-
    if present
      then
        either (const False) (const True)
          <$> trySync
            ( N.addWatch
                notify
                [N.MoveIn, N.Create, N.Delete, N.MoveSelf, N.DeleteSelf]
                (B.pack directory)
                (\event -> when (relevant event) (void (tryPutMVar changed ())))
            )
      else pure False
  trySync readAddresses >>= either (logLine . describe) (atomically . writeTVar addresses)
  void (timeout (if watching then 60000000 else 1000000) (takeMVar changed))

readAddresses :: IO Addresses
readAddresses = readOptionalFile observations >>= maybe (pure Map.empty) parse
  where
    parse bytes = do
      value <- decodeJson observations bytes
      either fail pure . flip parseEither value . withObject "peers" $ \o -> do
        version <- o .: "version"
        unless (version == (1 :: Int)) $ fail "Unsupported peer file version"
        Map.map (mapMaybe (readMaybe . T.unpack)) <$> o .: "peers"

data Tunnel = Tunnel
  { interface :: String,
    endpoint :: Endpoint,
    server :: IPv6,
    serverKey :: Bytes32,
    socket' :: Socket,
    report :: TVar Report
  }

prepare :: ((String, Endpoint), Socket) -> IO Tunnel
prepare ((interface, endpoint), s) = do
  server <- maybe (fail "Invalid server address") pure (readMaybe endpoint.address)
  serverKey <- maybe (fail "Invalid server key") pure (parseBase64 (TE.encodeUtf8 endpoint.publicKey))
  now <- monotonicMs
  tunnel <- Tunnel interface endpoint server serverKey s <$> newTVarIO (Report Nothing now Map.empty)
  device <- Device.readDevice interface
  -- A changed server key makes the old peer useless.
  Device.remove interface [key | key <- Map.keys device.peers, key /= serverKey]
  maybe (renewKey tunnel) (identify tunnel) (device.privateKey >>= publicOf)
  pure tunnel

publicOf :: ByteString -> Maybe Bytes32
publicOf = maybeCryptoError . X25519.secretKey >=> bytes32 . convert . X25519.toPublic

identity :: Endpoint -> GroupId
identity e = groupId (map TE.encodeUtf8 [e.cluster, e.member, e.group])

identify :: Tunnel -> Bytes32 -> IO ()
identify t key = Device.assign t.interface (clientAddress (identity t.endpoint) t.server key)

renewKey :: Tunnel -> IO ()
renewKey t = do
  secret <- X25519.generateSecretKey
  Device.remove t.interface [t.serverKey]
  Device.setPrivateKey t.interface (convert secret)
  maybe (fail "Invalid key") (identify t) (bytes32 (convert (X25519.toPublic secret)))

-- What the peer was last installed with, to leave a working one alone.
type Installed = Maybe (ByteString, IP)

keep :: TVar Addresses -> TVar Integer -> Tunnel -> IO ()
keep addresses resumed t = loop Nothing [] [] 0
  where
    current = Map.findWithDefault [] t.endpoint.connection
    loop :: Installed -> [IP] -> [(Bool, Credential)] -> Int -> IO ()
    loop installed before credentials failures = do
      (known, epoch) <- atomically $ do
        found <- current <$> readTVar addresses
        check (not (null found))
        (found,) <$> readTVar resumed
      -- A working address stays until the list changes.
      let settled = [ip | known == before, Just (_, ip) <- [installed], ip `elem` known]
          order = settled ++ filter (`notElem` settled) known
      result <- trySync $ do
        fresh <-
          trySync (readCredentials [t.endpoint.cluster, t.endpoint.member, t.endpoint.group] t.endpoint.publicKey t.endpoint.secrets) >>= \case
            Right (_, found) -> pure found
            Left e | null credentials -> fail (describe e)
            Left e -> credentials <$ logLine (describe e)
        (fresh,) <$> attempt t installed order fresh
      (next, found, wait, failed) <- case result of
        Left e -> do
          logLine (T.unpack t.endpoint.member ++ ": " ++ describe e)
          alive t
          pure (installed, credentials, backoff, failures + 1)
        Right (found, (outcome, next)) -> do
          note outcome
          when (outcome /= "registered" && failures == 0) $
            logLine (T.unpack t.endpoint.member ++ ": " ++ outcome)
          pure $ case outcome of
            "registered" -> (next, found, 30, 0)
            "rekeyed" -> (Nothing, found, 1, failures + 1)
            _ -> (next, found, backoff, failures + 1)
      jitter <- randomRIO (0.8, 1.2 :: Double)
      void . timeout (ceiling (jitter * fromIntegral (wait :: Int) * 1000000)) . atomically $
        (readTVar addresses >>= check . (/= known) . current) `orElse` (readTVar resumed >>= check . (/= epoch))
      loop next known found failed
      where
        backoff = min 30 (5 * 2 ^ min 3 failures)
    note outcome = atomically (modifyTVar' t.report (\r -> r {attempts = Map.insertWith (+) outcome 1 r.attempts}))

-- Tries the current key before the previous one at each address in turn.
attempt :: Tunnel -> Installed -> [IP] -> [(Bool, Credential)] -> IO (String, Installed)
attempt t installed order credentials = do
  device <- Device.readDevice t.interface
  key <- maybe (fail "The interface lost its key") pure (device.privateKey >>= publicOf)
  let group = identity t.endpoint
      go [] = do
        -- The peer may still be registered. Follow the server's new address.
        next <- case (installed, order) of
          (Just (psk, ip), first : _) | ip `notElem` order -> Just (psk, first) <$ dial psk first
          _ -> pure installed
        pure ("unanswered", next)
      go ((ip, (current, c)) : rest) =
        register t.socket' (ip, t.endpoint.registrationPort) c group key >>= \case
          Nothing -> go rest
          Just Refused -> pure ("refused", installed)
          -- After a lost reply the old credential can be superseded
          -- precisely because the member already accepted the new one.
          Just Unusable | not current -> go rest
          Just Unusable -> ("rekeyed", Nothing) <$ renewKey t
          Just status -> do
            let wanted = (tunnelKey c, ip)
                present = Map.member t.serverKey device.peers
                -- The server has no session. Ours would delay the handshake.
                reset = status == Installed && present
            when reset $ Device.remove t.interface [t.serverKey]
            when (reset || not present || installed /= Just wanted) $ uncurry dial wanted
            connected <- if status == Established then pure True else handshaken 25
            if connected then pure ("registered", Just wanted) else unanswered rest
      unanswered rest = if null rest then pure ("unreachable", Nothing) else go rest
      dial psk ip =
        Device.install t.interface (Change t.serverKey psk t.server (Just (B.pack (host ip ++ ":" ++ show t.endpoint.port))))
      handshaken :: Int -> IO Bool
      handshaken 0 = pure False
      handshaken n = do
        now <- Device.readDevice t.interface
        if isJust (Map.lookup t.serverKey now.peers >>= (.handshake))
          then pure True
          else threadDelay 200000 >> handshaken (n - 1)
  go [(ip, choice) | ip <- order, choice <- credentials]
  where
    host ip = case ip of
      IPv4 _ -> show ip
      IPv6 _ -> "[" ++ show ip ++ "]"

register :: Socket -> (IP, Int) -> Credential -> GroupId -> Bytes32 -> IO (Maybe Status)
register s (ip, port) c group key = do
  nonce <- getRandomBytes 32 >>= maybe (fail "Missing randomness") pure . bytes32
  ask (request c group key nonce) (challenged c group nonce) >>= \case
    Nothing -> pure Nothing
    Just cookie -> ask (proof c group key nonce cookie) (replied c group nonce)
  where
    target = SockAddrInet6 (fromIntegral port) 0 (toHostAddress6 mapped) 0
    mapped = case ip of
      IPv4 v4 -> ipv4ToIPv6 v4
      IPv6 v6 -> v6
    ask :: ByteString -> (ByteString -> Maybe a) -> IO (Maybe a)
    ask datagram matches = go [500000, 1000000, 1500000]
      where
        go [] = pure Nothing
        go (patience : rest) =
          trySync (sendTo s datagram target) >>= \case
            -- No route to this address.
            Left _ -> pure Nothing
            Right _ -> timeout patience wait >>= maybe (go rest) (pure . Just)
        wait = do
          (bytes, _) <- recvFrom s (datagramSize + 1)
          maybe wait pure (matches bytes)

observe :: Tunnel -> IO ()
observe t =
  trySync (Device.readDevice t.interface) >>= \case
    Left e -> logLine (describe e) >> alive t
    Right device -> do
      now <- monotonicMs
      let latest = Map.lookup t.serverKey device.peers >>= (.handshake)
      atomically . modifyTVar' t.report $ \r -> if r.stamp == latest then r else r {stamp = latest, seen = now}

-- Without its interface, the service starts over and creates it again.
alive :: Tunnel -> IO ()
alive t = do
  present <- Device.exists t.interface
  unless present $ die "The WireGuard interface is gone"

describeTunnel :: Integer -> Tunnel -> IO [Metric]
describeTunnel now t = do
  r <- readTVarIO t.report
  -- WireGuard renews a session in use every two minutes.
  let connected = isJust r.stamp && now - r.seen < 200000
      labels = [("cluster", T.unpack t.endpoint.cluster), ("member", T.unpack t.endpoint.member), ("group", T.unpack t.endpoint.group)]
  pure $
    Metric "idr_etcd_registration_connected" labels (if connected then 1 else 0)
      : [Metric "idr_etcd_registration_attempts_total" (labels ++ [("result", result)]) (fromInteger n) | (result, n) <- Map.toList r.attempts]
