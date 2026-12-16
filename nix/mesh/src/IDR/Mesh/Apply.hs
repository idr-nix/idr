{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- netd's side of convergence for one workload: declarations, routes, key
-- stores and WireGuard peers. The agent's desired state can only name
-- instances of declared services; netd derives their addresses and chooses
-- every secret.
module IDR.Mesh.Apply (Paths (..), Outcome (..), Serving, serving, apply, forwarded) where

import Control.Applicative ((<|>))
import Control.Monad (forM, forM_, guard, unless)
import Data.Aeson
import Data.ByteString (ByteString)
import Data.Foldable (toList)
import Data.IP (IP (IPv6))
import Data.List (find)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common
import IDR.Mesh.Desired qualified as D
import IDR.Mesh.Device qualified as Device
import IDR.Mesh.IP (parseIP)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.PSK qualified as PSK
import IDR.Mesh.PSK.Secret (Secret, secretHash, secretKey)
import IDR.Mesh.PeerData
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Transport (Selected (enlarged), isStable)
import IDR.Mesh.Transport qualified as Transport
import IDR.Mesh.WireGuard qualified as WG
import IDR.Netlink qualified as NL

-- Where one workload's declarations, PSK key stores and PSK status live.
data Paths = Paths {settings, keyStore, pskStatus :: FilePath}

data Outcome = Outcome
  { -- The workload's own WireGuard key.
    publicKey :: PublicKey,
    listenPort :: Int,
    -- The PSK adverts this configuration wants published.
    adverts :: Map ServiceId Advert,
    -- The key store files to write, whose kept keys changed.
    keyStores :: [(FilePath, ByteString)],
    -- When the earliest PSK switch that waits for its handshake window may
    -- proceed, in seconds since the epoch.
    switchAt :: Maybe Integer,
    -- The installed and the linked peers, by service and mesh address.
    installed :: [(ServiceId, Text, Maybe InstanceName)],
    localName :: Maybe (ServiceId, Text, InstanceName),
    -- The installed peers' weights, by mesh address; linked peers weigh 1.
    weights :: Map Text Int,
    readiness :: Map Text R.Readiness,
    -- The installed peers whose registration, or this workload's own, is not
    -- in etcd, by mesh address.
    absent :: Set Text,
    -- DNS aliases declared for peer services and local links.
    named :: [(Text, ServiceId)],
    -- The linked workloads, and the installed peer services this workload
    -- forwards for each.
    forwarding :: [(String, [ServiceId])]
  }

-- A desired peer netd installs, with the address netd derived for it.
data Install = Install
  { peer :: D.Peer,
    address :: Text,
    keys :: PSK.Keys,
    target :: Maybe Address,
    contact :: Maybe Address
  }

type Address = (IP, Int)

-- Addresses for new work. Draining peers retain their tunnel and stay in the
-- full membership view. Linked workloads retain their direct addressing. A
-- peer whose registration left etcd, as one on a machine that is cut off,
-- keeps its tunnel, but gets new work only while no registered instance of
-- its service is eligible: during an outage of etcd, or of this workload's
-- own registration, every instance stays.
type Serving = Map ServiceId (Map Text Int)

serving :: Outcome -> Serving
serving outcome = Map.map preferRegistered eligible
  where
    eligible =
      Map.fromListWith
        Map.union
        [ (service, Map.singleton at (Map.findWithDefault 1 at (weights outcome)))
        | (service, at, _) <- installed outcome,
          R.eligible (Map.findWithDefault R.ready at (readiness outcome))
        ]
    preferRegistered addresses =
      let registered = Map.withoutKeys addresses (absent outcome)
       in if Map.null registered then addresses else registered

-- Without a desired state only declarations, routes and key stores are
-- applied. The previous desired state tells which endpoints moved.
apply ::
  IO (IP -> Maybe Selected) ->
  PSK.Unreadable ->
  NS.Workload ->
  Paths ->
  Maybe D.Desired ->
  Maybe D.Desired ->
  IO Outcome
apply selection unreadable ns paths previous desired = do
  configured <- readJson (settings paths)
  let prefix = settingsPrefix configured
      declarations = settingsPeers configured
      declared = Map.keysSet declarations
      -- Linked peers on this machine, at their local instance.
      linked = Map.toList (settingsLinks configured)
      linkAddress (service, link) = meshAddress (linkPrefix link) service localInstance
      linkPeers = [(service, linkAddress l, Nothing) | l@(service, _) <- linked]
      names =
        [(name, service) | (service, aliases) <- Map.toList (settingsNames configured), name <- aliases]
          ++ [(name, service) | (service, link) <- linked, name <- linkNames link]
  interface <- WG.readInterface ns prefix
  current <- revokeUndeclared ns declared (WG.peers interface)
  reconcileRoutes ns prefix declared
  (stores, changed) <- PSK.syncKeys unreadable (keyStore paths) declarations desired
  let ownKey = WG.ownKey interface
      local = do
        (ident, label) <- desired >>= D.localName
        let service = settingsId configured
        pure (service, meshAddress prefix service ident, label)
      outcome switch installed' weights' health' absent' =
        Outcome ownKey (WG.listenPort interface) (fmap PSK.advert stores) changed switch installed' local weights' health' absent' names (forwarded configured)
  case desired of
    Nothing -> pure (outcome Nothing linkPeers Map.empty Map.empty Set.empty)
    Just d -> do
      ranges <- Transport.ranges
      peers <- installable ranges prefix declared ownKey stores d
      later <- install ranges selection ns prefix paths current (maybe Set.empty (moved d) previous) peers
      let weights' = Map.fromList [(address i, fromMaybe 1 (D.weight (peer i))) | i <- peers]
          health i = fromMaybe R.ready (D.readiness (peer i))
          health' = Map.fromList [(address i, health i) | i <- peers]
          absent' = Set.fromList [address i | i <- peers, not (D.present (peer i))]
      pure (outcome later ([(D.service (peer i), address i, D.instanceName (peer i)) | i <- peers] ++ linkPeers) weights' health' absent')

-- The linked workloads that this one forwards peer services for, with those
-- services.
forwarded :: Settings -> [(String, [ServiceId])]
forwarded configured =
  [(workload, linkForwards link) | link <- Map.elems (settingsLinks configured), Just workload <- [linkWorkload link], not (null (linkForwards link))]

-- Revoke undeclared peers even when the desired state or runtime secrets are
-- unavailable. Returns the peers that remain.
revokeUndeclared ::
  NS.Workload ->
  Set ServiceId ->
  Map PublicKey WG.Peer ->
  IO (Map PublicKey WG.Peer)
revokeUndeclared ns declared current = do
  let allowed = maybe False ((`Set.member` declared) . WG.subnetServiceId) . WG.subnet
      (kept, revoked) = Map.partition allowed current
  WG.removePeers ns (Map.keys revoked)
  pure kept

-- The desired peers this workload may install: their service is declared and
-- grants it, and a usable key is stored for it.
installable ::
  Transport.Ranges ->
  MeshPrefix ->
  Set ServiceId ->
  PublicKey ->
  Map ServiceId PSK.Keys ->
  D.Desired ->
  IO [Install]
installable ranges prefix declared ownKey stores d = do
  let candidates =
        [ (p, store)
        | p <- D.peers d,
          D.accepts p,
          Set.member (D.service p) declared,
          D.publicKey p /= ownKey,
          Just store <- [Map.lookup (D.service p) stores]
        ]
      chosen = map fst candidates
      slots = [(D.service p, D.instanceId p) | p <- chosen]
  unless (unique (map D.publicKey chosen) && unique slots) $
    fail "Duplicate peer key or address in desired mesh state"
  forM candidates $ \(p, store) ->
    Install p (meshAddress prefix (D.service p) (D.instanceId p)) store
      <$> endpointAddress ranges (D.endpoint p)
      <*> endpointAddress ranges (D.contact p)

-- An initiator whose endpoint moved starts over with a fresh peer, which
-- handshakes with the new endpoint at once. Otherwise the other end can keep
-- roaming it back to a failed address with handshakes sent from there, and
-- while it answers those it never sends its own. At stable addresses both ends
-- initiate, so both start over.
moved :: D.Desired -> D.Desired -> Set PublicKey
moved new old =
  Set.fromList
    [ D.publicKey p
    | way <- [D.endpoint, stableContact],
      let before = Map.fromList [(D.publicKey p, e) | p <- D.peers old, Just e <- [way p]],
      p <- D.peers new,
      Just to <- [way p],
      Just from <- [Map.lookup (D.publicKey p) before],
      to /= from
    ]
  where
    stableContact p = D.contact p <* guard (atStable p)

-- Whether the peer is reached at its machine's stable address.
atStable :: D.Peer -> Bool
atStable p = case D.endpoint p <|> D.contact p of
  Just D.ViaMachine {} -> True
  _ -> False

-- Removes the peers whose address changed and the restarted ones, then
-- configures every installable peer. A restarted peer keeps its installed key
-- and handshake time, so the switch rules still apply to it.
install ::
  Transport.Ranges ->
  IO (IP -> Maybe Selected) ->
  NS.Workload ->
  MeshPrefix ->
  Paths ->
  Map PublicKey WG.Peer ->
  Set PublicKey ->
  [Install] ->
  IO (Maybe Integer)
install ranges selection ns prefix paths current restart peers = do
  let addresses = Map.fromList [(D.publicKey (peer i), address i) | i <- peers]
      kept key = maybe False ((Map.lookup key addresses ==) . Just . WG.subnetAddress) . WG.subnet
      stale = Map.keysSet (Map.filterWithKey (\key -> not . kept key) current)
      remaining = Map.withoutKeys current stale
  WG.removePeers ns (Set.toList (Set.union stale restart))
  now <- floor <$> getPOSIXTime
  -- A stable address outlives changes of either end's network, and only
  -- idr-connectivity moves a peer between the two families. A peer that is new,
  -- or that a packet moved back to a direct address, goes to the selected one.
  let settled key = any (isStable ranges) (Map.lookup key (Map.withoutKeys remaining restart) >>= WG.endpoint)
      strays = [i | i <- peers, atStable (peer i), not (settled (D.publicKey (peer i)))]
  select <- if null strays then pure (const Nothing) else selection
  let routed =
        Map.fromList
          [ (D.publicKey (peer i), (maybe host Transport.address path, port, any enlarged path))
          | i <- strays,
            Just (host, port) <- [target i <|> contact i],
            let path = select host
          ]
      decisions = [decide now remaining (Set.member key restart) ((\(host, port, _) -> (host, port)) <$> Map.lookup key routed) i | i <- peers, let key = D.publicKey (peer i)]
  unless (null decisions) $
    WG.addConfiguration ns (T.intercalate "\n" (map entry decisions))
  -- idr-networkd gives peers on such a path a smaller route. WireGuard does not
  -- announce a peer, but replacing a route makes idr-networkd look at once.
  forM_ (find (\i -> any (\(_, _, large) -> large) (Map.lookup (D.publicKey (peer i)) routed)) strays) $ \i ->
    if isJust (A.slot (NS.serviceName ns))
      then A.announce ns
      else NS.run (NS.Pinned ns) (routeCommand "replace" (serviceRange prefix (D.service (peer i))))
  atomicWrite (pskStatus paths) (encodeState Netd.pskStatusVersion (map report decisions))
  pure (minimum <$> NE.nonEmpty (mapMaybe waits decisions))

-- A peer's configuration and PSK report, and when a key switch that waits may
-- proceed.
data Decision = Decision {entry :: Text, report :: Value, waits :: Maybe Integer}

-- A new peer gets the agreed key, or the wanted key when there is none. An
-- installed key changes only to the agreed key, and only within the switch
-- window.
decide :: Integer -> Map PublicKey WG.Peer -> Bool -> Maybe Address -> Install -> Decision
decide now installed restarted selected candidate =
  Decision (peerConfig key secret (address candidate) (renderAddress <$> to) keepsAlive) report' waiting
  where
    p = peer candidate
    store = keys candidate
    key = D.publicKey p
    present = if restarted then Nothing else Map.lookup key installed
    to
      | atStable p = selected
      | isJust (target candidate) = target candidate
      -- An installed peer keeps the endpoint that its handshakes taught.
      | isJust present = Nothing
      | otherwise = contact candidate
    -- Behind a stable address there can be a firewall at either end that only
    -- lets in what answers its own machine, and the path can change at any
    -- time. So both ends send, unless the peer left etcd and may be gone. An
    -- established session costs no more: WireGuard restarts the interval at
    -- each packet in either direction, and only one end renews the session.
    keepsAlive = isJust (target candidate) || (atStable p && D.present p && isJust (contact candidate))
    current = Map.lookup key installed >>= WG.presharedKey
    chosen = PSK.target (secretHash <$> current) (D.present p) (PSK.advert store) (D.agreed p)
    switching = any ((/= chosen) . secretHash) current
    closed = closedUntil now (Map.lookup key installed >>= WG.handshake)
    waiting = if switching then closed else Nothing
    blocked = isJust waiting
    next = if blocked then maybe chosen secretHash current else chosen
    known = toList (PSK.secrets store) ++ maybeToList current
    fallback = fromMaybe (NE.head (PSK.secrets store)) current
    secret = fromMaybe fallback (find ((== next) . secretHash) known)
    report' =
      object
        [ "publicKey" .= key,
          "installed" .= secretHash secret,
          "wanted" .= wanted (PSK.advert store),
          "agreed" .= D.agreed p
        ]

-- An installed key changes within 60 seconds after a handshake, so the other
-- end has time to follow before the next rekey about 120 seconds in. Once that
-- rekey is due it changes too: the other end may have switched already, and
-- the running session stays valid until 180 seconds while WireGuard retries
-- the handshake. Without a handshake there is no session to keep. Returns
-- when the window opens again while it is closed.
closedUntil :: Integer -> Maybe Integer -> Maybe Integer
closedUntil now (Just at) | now - at >= 60 && now - at < 120 = Just (at + 120)
closedUntil _ _ = Nothing

-- Without an endpoint, an installed peer keeps the one it has.
peerConfig :: PublicKey -> Secret -> Text -> Maybe Text -> Bool -> Text
peerConfig key secret address' endpoint keepsAlive =
  T.unlines $
    [ "[Peer]",
      "PublicKey = " <> publicKeyText key,
      "PresharedKey = " <> secretKey secret,
      "AllowedIPs = " <> address' <> "/128"
    ]
      ++ ["Endpoint = " <> to | Just to <- [endpoint]]
      ++ ["PersistentKeepalive = " <> if keepsAlive then "25" else "0"]

endpointAddress :: Transport.Ranges -> Maybe D.Endpoint -> IO (Maybe Address)
endpointAddress _ Nothing = pure Nothing
endpointAddress _ (Just (D.Direct host port)) = do
  ip <- maybe (fail "Invalid mesh peer endpoint address") pure (parseIP (T.unpack host))
  pure (Just (ip, port))
-- After disabling connectivity the last discovery snapshot may still
-- refer to a machine. Apply the other peers while discovery catches up.
endpointAddress ranges (Just (D.ViaMachine machine port)) =
  pure (fmap (\ip -> (ip, port)) (Transport.alias ranges machine))

-- An endpoint as WireGuard writes it, with brackets around IPv6 addresses.
renderAddress :: Address -> Text
renderAddress (ip, port) = bracketed <> ":" <> T.pack (show port)
  where
    rendered = T.pack (show ip)
    bracketed = if T.any (== ':') rendered then "[" <> rendered <> "]" else rendered

-- Routes ---------------------------------------------------------------------

data RouteChange = AddRoute ServiceId | RemoveRoute Text Int

-- One /96 route per declared service. Routes through a gateway are not
-- ours; a duplicated or zero metric is refused.
routeChanges :: MeshPrefix -> Set ServiceId -> [NL.Route] -> Either String [RouteChange]
routeChanges prefix declared routes = do
  managed <- traverse inspect [(r, network, service) | r <- routes, r.unicast && isNothing r.gateway, r.prefixLength == 96, Just (IPv6 network) <- [r.destination], Just service <- [WG.serviceRoute prefix network]]
  let present = Set.fromList [s | (s, _, _) <- managed]
      removals = [RemoveRoute (T.pack (show network) <> "/96") metric | (s, network, metric) <- managed, Set.notMember s declared]
  pure (removals ++ map AddRoute (Set.toList (Set.difference declared present)))
  where
    counts = Map.fromListWith (+) [((r.destination, r.prefixLength, r.metric), 1 :: Int) | r <- routes]
    inspect (r, network, service) = case r.metric of
      Just metric
        | metric > 0 && Map.lookup (r.destination, r.prefixLength, r.metric) counts == Just 1 -> Right (service, network, metric)
      _ -> Left "Invalid or ambiguous metric on managed mesh route"

reconcileRoutes :: NS.Workload -> MeshPrefix -> Set ServiceId -> IO ()
reconcileRoutes ns prefix declared = do
  routes <- Device.inspect . NL.withRouteIn (NS.path (NS.Pinned ns)) $ \s -> do
    device <- NL.interfaceIndex s "idr-mesh"
    found <- NL.routes s NL.ipv6 static
    pure [r | r <- found, isJust device && r.output == device && r.table == mainTable]
  changes <- either fail pure (routeChanges prefix declared routes)
  forM_ changes $ \case
    RemoveRoute dst metric -> NS.run (NS.Pinned ns) (routeCommand "del" dst ++ ["metric", show metric])
    AddRoute service -> NS.run (NS.Pinned ns) (routeCommand "add" (serviceRange prefix service))
  where
    -- RTPROT_STATIC and RT_TABLE_MAIN.
    static = 4
    mainTable = 254

routeTable :: [String]
routeTable = ["table", "main", "dev", "idr-mesh", "proto", "static"]

routeCommand :: String -> Text -> [String]
routeCommand action dst = ["ip", "-6", "route", action, T.unpack dst] ++ routeTable

serviceRange :: MeshPrefix -> ServiceId -> Text
serviceRange prefix service = meshAddress prefix service (instanceIdFromWord32 0) <> "/96"
