-- The server's peers live only in the kernel. After a restart, a peer's
-- preshared key and address tell which group registered it. A peer of a
-- removed group, or with a retired key, belongs to none and is removed.
module Server (serve) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Concurrent.MVar
import Control.Monad (forM, forM_, forever, unless, void, when)
import Crypto.Error (CryptoFailable (..))
import Crypto.PubKey.Curve25519 qualified as X25519
import Crypto.Random (getRandomBytes)
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as B
import Data.Char (isSpace)
import Data.IP (IP (..), IPv6, fromIPv6b)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Device (Change (..), Device (..), Handshake, Peer (..))
import Device qualified
import IDR.Common.File (readRegularFile)
import IDR.Common.Log (describe, logLine, trySync)
import MAlonzo.Code.Admission (decide, retain)
import Metrics
import Network.Socket
import Network.Socket.ByteString (recvMsg, sendMsg)
import Protocol
import Settings
import Step
import System.Exit (die)
import System.Systemd.Daemon (notifyReady)
import Text.Read (readMaybe)

data Entry = Entry
  { owner :: GroupId,
    current :: Bool,
    address :: IPv6,
    stamp :: Maybe Handshake,
    -- The last handshake or proof, in monotonic milliseconds.
    since :: Integer
  }

data Member = Member {name :: Text, rules :: Group, credentials :: [(Bool, Credential)]}

data State = State
  { members :: Map GroupId Member,
    entries :: Map Bytes32 Entry,
    counts :: Map (String, [(String, String)]) Integer
  }

count :: String -> [(String, String)] -> State -> State
count metric labels s = s {counts = Map.insertWith (+) (metric, labels) 1 s.counts}

serve :: Server -> Socket -> IO ()
serve settings s = do
  server <- maybe (fail "Invalid address") pure (readMaybe settings.address)
  own <- maybe (fail "Invalid public key") pure (parseBase64 (TE.encodeUtf8 settings.publicKey))
  forM_ settings.groups $ \g ->
    when (min g.graceSeconds g.idleSeconds * 1000 < cookieLifetime) $ fail "A registration must outlive its challenge"
  members <- Map.fromList <$> mapM (readMember settings) (Map.toList settings.groups)
  privateKey settings own >>= Device.setPrivateKey settings.interface
  Device.listenOn settings.interface settings.port
  Device.assign settings.interface server
  state <- newMVar (State members Map.empty Map.empty)
  maintain settings server own state
  void notifyReady
  cookies <- newCookieKey
  setSocketOption s RecvIPv6PktInfo 1
  race_
    (forever (threadDelay 10000000 >> maintain settings server own state))
    (forever (answer settings server own cookies state s))

readMember :: Server -> (Text, Group) -> IO (GroupId, Member)
readMember settings (name, rules) = do
  (ident, credentials) <- readCredentials [settings.cluster, settings.member, name] settings.publicKey rules.secrets
  pure (ident, Member name rules credentials)

-- Clients trust the configured public key, so another private key cannot serve.
privateKey :: Server -> Bytes32 -> IO ByteString
privateKey settings own = do
  file <- readRegularFile settings.privateKey
  key <- either (const (fail "The WireGuard private key is not Base64")) pure (B64.decode (B.dropWhileEnd isSpace file))
  case X25519.secretKey key of
    CryptoPassed secret
      | bytes32 (convert (X25519.toPublic secret)) == Just own -> pure key
      | otherwise -> fail "clientNetwork.publicKey does not belong to clientNetwork.privateKey"
    CryptoFailed _ -> fail "The WireGuard private key is invalid"

answer :: Server -> IPv6 -> Bytes32 -> CookieKey -> MVar State -> Socket -> IO ()
answer settings server own cookies state s = do
  -- One byte more shows an oversized datagram.
  (source, datagram, control, _) <- recvMsg s (datagramSize + 1) 128 mempty
  outcome <- trySync $ do
    now <- monotonicMs
    random <- getRandomBytes 16
    modifyMVar state $ \st -> do
      let known group = maybe [] (.credentials) (Map.lookup group st.members)
      case receive cookies now random source known datagram of
        Dropped reason -> pure (count "dropped" [("reason", reason)] st, Nothing)
        Answer bytes -> pure (st, Just bytes)
        Registration p -> do
          (next, status) <- register settings server own now p st
          pure (next, Just (conclude p status))
  -- A machine with several addresses answers from the one that was asked.
  let from = [encodeCmsg (IPv6PktInfo 0 to) | Just (IPv6PktInfo _ to) <- [lookupCmsg CmsgIdIPv6PktInfo control >>= decodeCmsg]]
  case outcome of
    Left e -> logLine ("Registration failed: " ++ describe e) >> alive settings
    Right Nothing -> pure ()
    Right (Just bytes) -> void (trySync (sendMsg s source [bytes] from mempty))

-- A registration never touches the endpoint of a peer: the handshake sets it.
register :: Server -> IPv6 -> Bytes32 -> Integer -> Proven -> State -> IO (State, Status)
register settings server own now p st = case Map.lookup p.group st.members of
  Nothing -> pure (st, Refused)
  Just m -> do
    let ip = clientAddress p.group server p.key
        known = Map.lookup p.key st.entries
        mine = [e | e <- Map.elems st.entries, e.owner == p.group]
        -- Low addresses belong to the server.
        reserved = p.key == own || all (== 0) (take 6 (drop 8 (fromIPv6b ip)))
        taken = reserved || any (\(k, e) -> k /= p.key && e.address == ip) (Map.toList st.entries)
        step = case known of
          -- A key that registered with another group stays with it.
          Just e | e.owner /= p.group -> Collision
          _ -> decide ((.current) <$> known) p.current taken (toInteger (length mine)) m.rules.limit
        entry = Entry p.group p.current ip Nothing now
        write = Device.install settings.interface (Change p.key (tunnelKey p.shared) ip Nothing)
        keep e = st {entries = Map.insert p.key e st.entries}
        established e = if isJust e.stamp then Established else Installed
    (next, status) <- case (step, known) of
      (Add, _) -> (keep entry, Installed) <$ write
      (Renew, Just e) -> (keep e {current = True, since = now}, established e) <$ write
      (Keep, Just e) -> pure (keep e {since = now}, established e)
      (Full, _) -> pure (st, Refused)
      _ -> pure (st, Unusable)
    when (step `elem` [Add, Full, Collision, Superseded]) $
      logLine ("Group " ++ T.unpack m.name ++ ", " ++ show ip ++ ": " ++ show step)
    pure (count "registrations" [("group", T.unpack m.name), ("result", map lower (show step))] next, status)
  where
    lower c = fromMaybe c (lookup c (zip ['A' .. 'Z'] ['a' .. 'z']))

maintain :: Server -> IPv6 -> Bytes32 -> MVar State -> IO ()
maintain settings server own state = do
  began <- monotonicMs
  result <- trySync $ modifyMVar_ state $ \st -> do
    -- A key that cannot be read revokes nobody.
    members <- fmap Map.fromList . forM (Map.toList settings.groups) $ \(name, rules) ->
      trySync (readMember settings (name, rules)) >>= \case
        Right m -> pure m
        Left e -> do
          logLine ("Group " ++ T.unpack name ++ " keeps its keys: " ++ describe e)
          maybe (fail "Missing group") pure (find ((== name) . (.name) . snd) (Map.toList st.members))
    device <- Device.readDevice settings.interface
    -- An interface that was replaced has no key.
    unless (isJust device.privateKey && device.listenPort == settings.port) $ fail "The interface lost its configuration"
    now <- monotonicMs
    let seen = Map.mapWithKey (classify members now st.entries) device.peers
        (stale, live) = Map.partition (maybe True (expired members now)) seen
        removed = [if isJust e then "expired" else "revoked" | e <- Map.elems stale]
    Device.remove settings.interface (Map.keys stale)
    unless (null removed) $ logLine (show (length removed) ++ " peers removed: " ++ unwords removed)
    pure (foldr (\why -> count "removed" [("reason", why)]) st {members, entries = Map.mapMaybe id live} removed)
  either (\e -> logLine ("Maintenance failed: " ++ describe e) >> alive settings) pure result
  ended <- monotonicMs
  st <- readMVar state
  forM_ settings.metrics $ \path ->
    trySync (publish path (report settings st (either (const False) (const True) result) (ended - began))) >>= either (logLine . describe) pure
  where
    classify members now before key peer = listToMaybe (mapMaybe match (Map.toList members))
      where
        match (group, m) = do
          (current, _) <- find (\(_, c) -> sameKey c peer.presharedKey) m.credentials
          let ip = clientAddress group server key
              old = Map.lookup key before
              since = case old of
                Just e | e.stamp == peer.handshake -> e.since
                _ -> now
          if peer.allowed == [(IPv6 ip, 128)] && key /= own
            then Just (Entry group current ip peer.handshake since)
            else Nothing
    expired members now e = case Map.lookup e.owner members of
      Nothing -> True
      Just m -> not (retain now e.since (isJust e.stamp) (m.rules.graceSeconds * 1000) (m.rules.idleSeconds * 1000))

-- Without its interface, the service starts over and creates it again.
alive :: Server -> IO ()
alive settings = do
  present <- Device.exists settings.interface
  unless present $ die "The WireGuard interface is gone"

report :: Server -> State -> Bool -> Integer -> [Metric]
report settings st ok elapsed =
  map labelled $
    [ Metric "maintenance_seconds" [] (fromInteger elapsed / 1000),
      Metric "maintenance_ok" [] (if ok then 1 else 0)
    ]
      ++ concat
        [ [ Metric "peers" group (total (const True)),
            Metric "peers_established" group (total (isJust . (.stamp))),
            Metric "peers_limit" group (fromInteger m.rules.limit)
          ]
        | (ident, m) <- Map.toList st.members,
          let group = [("group", T.unpack m.name)]
              total wanted = fromIntegral (length [() | e <- Map.elems st.entries, e.owner == ident, wanted e])
        ]
      ++ [Metric (name ++ "_total") labels (fromInteger n) | ((name, labels), n) <- Map.toList st.counts]
  where
    labelled (Metric name labels n) = Metric ("idr_etcd_admission_" ++ name) ([("cluster", T.unpack settings.cluster), ("member", T.unpack settings.member)] ++ labels) n
