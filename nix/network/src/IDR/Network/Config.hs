{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- All addresses, selectors and device names cross the same parser during
-- the build and on activation. The daemon accepts no commands from workloads.
module IDR.Network.Config where

import Control.Monad (forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString.Char8 qualified as BS
import Data.Char (isAlphaNum, isAscii, isDigit)
import Data.IP (AddrRange, IP (..), IPv4, IPv6, addr, fromIPv6, isMatchedTo, makeAddrRange, mlen, toIPv6)
import Data.List (nub, sortOn, (\\))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, mapMaybe, maybeToList)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Common.Workspace (Workspace)
import IDR.Common.Workspace qualified as Workspace
import Network.URI (isIPv4address, isIPv6address)
import Text.Read (readMaybe)

type Topology = Map Name Namespace

data Config = Config
  { generation :: String,
    namespaces :: Topology,
    devices :: [Interface],
    excludedInterfaces :: [Device],
    proxies :: Map String String,
    units :: Map String Requirements,
    wireguardMTU :: [WireGuardMTU],
    connectivity :: Bool,
    interval :: Int
  }

data WireGuardMTU = WireGuardMTU
  { namespace :: Name,
    interface :: Device,
    transportNamespace :: Name,
    fallbackMTU :: Maybe Int,
    maxPathMTU :: Int,
    -- Follow uplink routes and probe. Otherwise only make room for the
    -- extra headers of a published path.
    adaptive :: Bool
  }
  deriving (Eq, Ord, Show)

instance FromJSON WireGuardMTU where
  parseJSON = withObject "WireGuard MTU interface" $ \o ->
    WireGuardMTU <$> o .: "namespace" <*> o .: "interface" <*> o .: "transportNamespace" <*> o .:? "fallbackMTU" <*> o .: "maxPathMTU" <*> o .:? "adaptive" .!= True

data Requirements = Requirements {namespace :: Name, requiredLinks :: [Name], interfaces :: [Device]} deriving (Generic, FromJSON)

newtype Name = Name {label :: String}
  deriving stock (Show, Eq, Ord)
  deriving newtype (ToJSON, FromJSON, ToJSONKey, FromJSONKey)

newtype Device = Device {device :: String}
  deriving stock (Show, Eq, Ord)
  deriving newtype (ToJSON)

instance FromJSON Device where
  parseJSON = withText "interface name" $ \t -> do
    unless (T.length t >= 1 && T.length t <= 15 && T.all (\c -> isAscii c && (isAlphaNum c || c `elem` ("-._" :: String))) t && t `notElem` [".", ".."]) (fail "Invalid interface name")
    pure (Device (T.unpack t))

digest :: String -> String
digest s = show (hash (BS.pack s) :: Digest SHA256)

data Family = V4 | V6 deriving (Eq, Ord, Show)

family :: IP -> Family
family IPv4 {} = V4
family IPv6 {} = V6

data Prefix = V4Range (AddrRange IPv4) | V6Range (AddrRange IPv6) deriving (Eq, Ord)

instance ToJSON Prefix where
  toJSON = toJSON . show

instance Show Prefix where
  show (V4Range r) = show r
  show (V6Range r) = show r

network :: Prefix -> IP
network (V4Range r) = IPv4 (addr r)
network (V6Range r) = IPv6 (addr r)

bits :: Prefix -> Int
bits (V4Range r) = mlen r
bits (V6Range r) = mlen r

parseAddress :: String -> Parser IP
parseAddress s
  | isIPv4address s || isIPv6address s, Just ip <- readMaybe s = pure ip
  | otherwise = fail ("Invalid IP address: " ++ s)

data Address = Address IP Int deriving (Eq, Show)

instance FromJSON Address where
  parseJSON = withText "IP prefix" $ \value -> do
    let (literal, suffix) = break (== '/') (T.unpack value)
    ip <- parseAddress literal
    let width = if family ip == V4 then 32 else 128
    mask <- case suffix of
      [] -> pure width
      '/' : xs | all isDigit xs, Just n <- readMaybe xs, n >= 0 && n <= width -> pure n
      _ -> fail ("Invalid prefix length in " ++ T.unpack value)
    pure (Address ip mask)

instance FromJSON Prefix where
  parseJSON v = do
    Address ip mask <- parseJSON v
    let r = case ip of
          IPv4 a -> V4Range (makeAddrRange a mask)
          IPv6 a -> V6Range (makeAddrRange a mask)
    unless (network r == ip) $ fail ("Non-network address " ++ show ip ++ ", use " ++ show r)
    pure r

data Ports = Ports {lower :: Int, upper :: Int} deriving (Show, Eq, Ord, Generic, ToJSON)

instance FromJSON Ports where
  parseJSON v = do
    p <- case v of
      Number _ -> do
        n <- parseJSON v
        pure (Ports n n)
      _ -> withObject "port range" (\o -> Ports <$> o .: "from" <*> o .: "to") v
    unless (p.lower >= 1 && p.lower <= p.upper && p.upper <= 65535) (fail "Invalid port range")
    pure p

overlap :: Ports -> Ports -> Bool
overlap a b = a.lower <= b.upper && b.lower <= a.upper

portsText :: Ports -> String
portsText p
  | p.lower == p.upper = show p.lower
  | otherwise = show p.lower ++ "-" ++ show p.upper

data Proto = TCP | UDP deriving (Show, Eq, Ord)

instance FromJSON Proto where
  parseJSON = withText "protocol" $ \case
    "tcp" -> pure TCP
    "udp" -> pure UDP
    _ -> fail "Expected tcp or udp"

protocol :: Proto -> String
protocol TCP = "tcp"
protocol UDP = "udp"

data Traffic = All | Only Proto (Maybe Ports) deriving (Show, Eq, Ord)

data Route = Route {destination :: Prefix, traffic :: Traffic, via :: Maybe Device, priority :: Int, masquerade :: Bool, workspace :: Bool} deriving (Eq, Show, Ord)

routesFrom :: Value -> Parser [Route]
routesFrom = withObject "route" $ \o -> do
  ranges <- o .: "destinations"
  unless (not (null ranges)) (fail "Empty route destinations")
  selector <-
    (,) <$> o .:? "proto" <*> o .:? "port" >>= \case
      (Nothing, Nothing) -> pure All
      (Just proto, ports) -> pure (Only proto ports)
      _ -> fail "A port requires a protocol"
  interface <- o .:? "interface"
  priority <- o .: "priority"
  nat <- o .: "masquerade"
  workspace <- o .:? "workspace" .!= False
  when workspace $ forM_ ranges $ \prefix ->
    unless (bits prefix == 128) $ fail "Workspace routes need individual IPv6 addresses"
  pure [Route prefix selector interface priority nat workspace | prefix <- ranges]

-- A workspace is chosen at boot. Never grant an entire QEMU prefix or
-- install the placeholder address on a production machine.
workspaceRoutes :: Maybe Workspace -> Config -> Config
workspaceRoutes current cfg = cfg {namespaces = fmap space cfg.namespaces}
  where
    space ns = ns {links = fmap link ns.links}
    link e = e {routes = mapMaybe expand e.routes}
    expand r
      | not r.workspace = Just r
      | Just workspace <- current,
        IPv6 ip <- network r.destination =
          let vm = toIPv6 (Workspace.place workspace (fromIPv6 ip))
           in Just r {destination = V6Range (makeAddrRange vm 128)}
      | otherwise = Nothing

rank :: Route -> (Int, Down Int, Int)
rank r = (r.priority, Down (bits r.destination), width r.traffic)
  where
    width All = 65536
    width (Only _ Nothing) = 65535
    width (Only _ (Just p)) = p.upper - p.lower

collide :: Route -> Route -> Bool
collide a b =
  rank a == rank b
    && a.destination == b.destination
    && case (a.traffic, b.traffic) of
      (Only p (Just x), Only q (Just y)) -> p == q && overlap x y
      (Only p _, Only q _) -> p == q
      _ -> True

data Port = Port {proto :: Proto, port :: Ports} deriving (Show, Eq, Generic, FromJSON)

data Inbound = Inbound {listener :: Port, localAddresses :: [IP]} deriving (Show, Eq)

instance FromJSON Inbound where
  parseJSON v = withObject "inbound port" (\o -> Inbound <$> parseJSON v <*> (mapM parseAddress =<< o .:? "localAddresses" .!= [])) v

loopback4 :: IP -> Bool
loopback4 (IPv4 a) = a `isMatchedTo` "127.0.0.0/8"
loopback4 _ = False

-- The UDP receipt uses the Show representation to recognize unchanged
-- mappings across deployments. Keep TCP handoff policy out of that identity.
data Publication = Publication {listener :: Port, sources :: [Prefix], interface :: Maybe Device, address :: Maybe IP, target :: Ports} deriving (Show, Eq)

publicationFrom :: Value -> Parser (Publication, Bool)
publicationFrom = withObject "publication" $ \o -> do
  p <- parseJSON (Object o)
  target <- o .:? "targetPort"
  case target of
    Just t | p.port.lower /= p.port.upper || t.lower /= t.upper -> fail "A remapped port must be a single port"
    _ -> pure ()
  scopes <- o .: "sources"
  dest <- traverse parseAddress =<< o .:? "address"
  when (maybe False (\ip -> any ((/= family ip) . family . network) scopes) dest) $ fail "Publication sources and address have different families"
  early <- o .:? "early" .!= False
  when (early && p.proto /= TCP) $ fail "Only TCP publications can precede the UDP handoff"
  interface <- o .:? "interface"
  pure (Publication p scopes interface dest (maybe p.port id target), early)

permits :: Family -> Publication -> Bool
permits f p = all ((== f) . family) p.address && (null p.sources || any ((== f) . family . network) p.sources)

-- Nix checks identical selectors. Here we can also compare equivalent
-- spellings of an address and overlapping client networks.
intersects :: Publication -> Publication -> Bool
intersects a b =
  a.listener.proto == b.listener.proto
    && overlap a.listener.port b.listener.port
    && compatible a.interface b.interface
    && compatible a.address b.address
    && any common [V4, V6]
  where
    compatible (Just x) (Just y) = x == y
    compatible _ _ = True
    scopes f p = [s | s <- p.sources, family (network s) == f]
    common f =
      permits f a
        && permits f b
        && (null a.sources || null b.sources || or [meet x y | x <- scopes f a, y <- scopes f b])
    meet (V4Range x) (V4Range y) = addr x `isMatchedTo` y || addr y `isMatchedTo` x
    meet (V6Range x) (V6Range y) = addr x `isMatchedTo` y || addr y `isMatchedTo` x
    meet _ _ = False

-- An integration can reserve its own source and destination addresses
-- on a link. Its firewall authorizes access on those addresses.
data Channel = Channel {local :: IP, remote :: IP, reaches :: [Prefix], forwardDevice :: Device} deriving (Eq, Show)

instance FromJSON Channel where
  parseJSON = withObject "link channel" $ \o ->
    Channel <$> (o .: "local" >>= parseAddress) <*> (o .: "remote" >>= parseAddress) <*> o .: "reaches" <*> o .: "forwardDevice"

data NatSource = NatSource {interface :: Device, sources :: [Prefix]} deriving (Eq, Show, Generic, FromJSON)

data End = End
  { nic :: Device,
    required :: Bool,
    ipv4 :: Bool,
    inbound :: [Inbound],
    publish :: [Publication],
    early :: [Publication],
    routes :: [Route],
    natSources :: [NatSource],
    input :: String,
    output :: String,
    symmetric :: Bool,
    channel :: Maybe Channel
  }
  deriving (Eq, Show)

-- Publications that wait until their receivers are ready.
deferred :: End -> [Publication]
deferred end = end.publish \\ end.early

attachedSources :: End -> Family -> [(Device, [Prefix])]
attachedSources endpoint f =
  [ (s.interface, sources)
  | any ((== f) . family . network . (.destination)) endpoint.routes,
    s <- endpoint.natSources,
    let sources = filter ((== f) . family . network) s.sources,
    not (null sources)
  ]

instance FromJSON End where
  parseJSON = withObject "link" $ \o -> do
    routes <- concat <$> (mapM routesFrom =<< (o .: "routes" :: Parser [Value]))
    publications <- mapM publicationFrom =<< o .: "publish"
    End
      <$> o .: "device"
      <*> o .: "required"
      <*> o .: "ipv4"
      <*> o .: "inbound"
      <*> pure (map fst publications)
      <*> pure [p | (p, True) <- publications]
      <*> pure (nub routes)
      <*> o .:? "natSources" .!= []
      <*> o .: "input"
      <*> o .: "output"
      <*> o .: "symmetric"
      <*> o .:? "channel"

data Table = Table {familyName :: String, name :: String, body :: String} deriving (Generic, FromJSON, Show, Eq)

data Redirect = Redirect {address :: String, proto :: Proto, port :: Int, proxyPort :: Int} deriving (Generic, FromJSON, Show, Eq)

data Netdev = Netdev {nic :: Device, kind :: String, configuration :: Maybe String} deriving (Generic, FromJSON, Eq, Show)

data Namespace = Namespace
  { path :: FilePath,
    public :: Maybe FilePath,
    ipv6 :: IP,
    ipv4 :: Maybe IP,
    links :: Map Name End,
    tables :: [Table],
    redirects :: [Redirect],
    reservedUDP :: [Ports],
    uplinks :: Maybe [Device],
    uplinkInput :: String,
    netdevs :: [Netdev],
    protected :: [Prefix],
    mainTablePrefixes :: [Prefix]
  }
  deriving (Eq, Show)

instance FromJSON Namespace where
  parseJSON = withObject "namespace" $ \o -> do
    v6 <- o .: "ipv6" >>= parseAddress
    v4 <- traverse parseAddress =<< o .:? "ipv4"
    unless (family v6 == V6 && all ((== V4) . family) v4) (fail "Wrong family for a namespace address")
    Namespace
      <$> o .: "path"
      <*> o .:? "public"
      <*> pure v6
      <*> pure v4
      <*> o .: "links"
      <*> o .: "tables"
      <*> o .: "redirects"
      <*> o .: "reservedUDP"
      <*> o .:? "uplinks"
      <*> o .:? "uplinkInput" .!= ""
      <*> o .:? "netdevs" .!= []
      <*> o .: "protected"
      <*> o .:? "mainTablePrefixes" .!= []

-- A namespace that another program owns and connects.
bare :: FilePath -> Namespace
bare path = Namespace path Nothing "::" Nothing M.empty [] [] [] Nothing "" [] [] []

data Origin = Hardware String | Virtual Device String String deriving (Eq, Show)

-- An ipvlan parent shares its mode. A passthrough macvlan needs
-- exclusive use of the parent, as do different driver families.
incompatible :: Origin -> Origin -> Bool
incompatible (Virtual p a x) (Virtual q b y) =
  p == q && (a /= b || x == "passthru" || y == "passthru" || (a == "ipvlan" && x /= y))
incompatible _ _ = False

data Interface = Interface
  { namespace :: Name,
    nic :: Device,
    required :: Bool,
    origin :: Origin,
    expected :: [Address]
  }
  deriving (Eq, Show)

-- Networkd can change addresses and readiness without replacing a device.
identity :: Interface -> (Name, Device, Origin)
identity d = (d.namespace, d.nic, d.origin)

instance FromJSON Interface where
  parseJSON = withObject "interface" $ \o -> do
    origin <-
      o .: "kind" >>= \case
        "dedicated" -> Hardware <$> o .: "macAddress"
        k | k `elem` ["ipvlan", "macvlan"] -> Virtual <$> o .: "parent" <*> pure k <*> o .: "mode"
        _ -> fail "Unknown interface type"
    Interface <$> o .: "namespace" <*> o .: "name" <*> o .: "required" <*> pure origin <*> o .: "addresses"

-- Each end is paired with its declaration on the other side. A missing
-- counterpart in the input is an error, never an implicit open link.
data Link = Link
  { here :: Name,
    there :: Name,
    local :: End,
    remote :: End,
    owner :: String,
    table :: Int
  }
  deriving (Eq, Show)

mkLink :: Name -> Name -> End -> End -> Link
mkLink a b x y =
  let identifier = digest (show (min a b, max a b))
      slot = 0x4d000000 + read ("0x" ++ take 6 identifier)
   in Link a b x y ("idr-network-" ++ take 32 identifier) slot

reverseLink :: Link -> Link
reverseLink l = mkLink l.there l.here l.remote l.local

connections :: Topology -> Name -> [Link]
connections ns name =
  [ mkLink name peer e ((ns M.! peer).links M.! name)
  | (peer, e) <- M.toList (ns M.! name).links
  ]

addresses :: Topology -> Link -> [(IP, IP)]
addresses ns link =
  (a.ipv6, b.ipv6)
    : [(x, y) | link.local.ipv4, Just x <- [a.ipv4], Just y <- [b.ipv4]]
  where
    a = ns M.! link.here
    b = ns M.! link.there

ordered :: [Link] -> [(Route, Link)]
ordered links = sortOn (rank . fst) [(r, l) | l <- links, r <- l.local.routes]

instance FromJSON Config where
  parseJSON = withObject "network configuration" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "Unsupported network configuration version")
    cfg <-
      Config
        <$> o .: "generation"
        <*> o .: "namespaces"
        <*> o .: "devices"
        <*> o .:? "excludedInterfaces" .!= []
        <*> o .:? "proxies" .!= M.empty
        <*> o .: "units"
        <*> o .:? "wireguardMTU" .!= []
        <*> o .:? "connectivity" .!= False
        <*> o .: "interval"
    validate cfg
    pure cfg

-- Check new deployments without making an older journal unreadable
-- when switching away from a conflicting address.
checkAddresses :: Config -> IO ()
checkAddresses cfg = do
  forM_ cfg.devices $ \a ->
    forM_ cfg.devices $ \b ->
      when (a.nic /= b.nic || a.namespace /= b.namespace) $
        when (incompatible a.origin b.origin) $
          fail ("Incompatible virtual devices on the same parent: " ++ show (identity a, identity b))
  let ranges = nub (concatMap (.protected) (M.elems cfg.namespaces))
      unusable (IPv4 a) = any (a `isMatchedTo`) ["0.0.0.0/8", "127.0.0.0/8", "224.0.0.0/4", "255.255.255.255/32"]
      unusable (IPv6 a) = any (a `isMatchedTo`) ["::/128", "::1/128", "::ffff:0:0/96", "ff00::/8"]
  forM_ (M.toList cfg.namespaces) $ \(name, ns) -> do
    when (ns.public /= Nothing && ns.uplinks == Just []) $
      forM_ (connections cfg.namespaces name) $ \l ->
        when (any ((== Nothing) . (.via)) l.remote.routes || any ((== Nothing) . (.interface)) l.remote.publish) $
          fail ("No uplinks in " ++ name.label ++ " for " ++ l.there.label ++ ". Assign a device or select an explicit interface.")
    forM_ (ns.ipv6 : maybeToList ns.ipv4) $ \address ->
      when (unusable address) (fail ("Unusable namespace address for " ++ name.label ++ ": " ++ show address))
    forM_ [p | p@(V6Range r) <- ranges, IPv6 a <- [ns.ipv6], a `isMatchedTo` r] $ \p ->
      fail ("Namespace " ++ name.label ++ " address " ++ show ns.ipv6 ++ " overlaps protected network " ++ show p)

validate :: Config -> Parser ()
validate cfg = do
  let spaces = cfg.namespaces
      distinct what xs = unless (Set.size (Set.fromList xs) == length xs) $ fail ("Duplicate " ++ what)
  unless (length cfg.generation == 64 && all (\c -> isDigit c || c `elem` ("abcdef" :: String)) cfg.generation) $
    fail "Invalid network generation"
  unless (cfg.interval > 0 && M.member (Name "root") spaces) $ fail "Invalid network inventory"
  distinct "namespace address" (map (.ipv6) (M.elems spaces) ++ mapMaybe (.ipv4) (M.elems spaces))
  distinct "namespace path" (map (.path) (M.elems spaces))
  distinct "public name" (mapMaybe (.public) (M.elems spaces))
  distinct "WireGuard MTU interface" [(wg.namespace, wg.interface) | wg <- cfg.wireguardMTU]
  forM_ cfg.wireguardMTU $ \wg -> do
    unless (M.member wg.namespace spaces && M.member wg.transportNamespace spaces) $
      fail ("Unknown namespace for WireGuard MTU management: " ++ show wg)
    unless (wg.maxPathMTU >= 1280 && wg.maxPathMTU <= 65535) $
      fail ("Invalid maximum path MTU for " ++ show wg.interface)
    unless (all (\mtu -> mtu >= 1280 && mtu <= 65455) wg.fallbackMTU) $
      fail ("Invalid WireGuard fallback MTU for " ++ show wg.interface)
  forM_ cfg.devices $ \d ->
    unless (M.member d.namespace spaces) $
      fail ("Unknown destination namespace for " ++ d.nic.device)
  forM_ (M.toList cfg.units) $ \(unit, req) -> do
    unless (unit `notElem` ["", ".", ".."] && all (\c -> c /= '/' && c /= '\0') unit) $
      fail ("Invalid unit " ++ unit)
    unless (M.member req.namespace spaces) $ fail ("Unknown namespace of " ++ unit)
  distinct "interface assignment" [(i.namespace, i.nic) | i <- cfg.devices]
  distinct "NIC" [mac | i <- cfg.devices, Hardware mac <- [i.origin]]
  forM_ (M.toList spaces) $ \(name, s) -> do
    let text = name.label
    unless (text `notElem` ["", ".", ".."] && length text <= 225 && all (\c -> isAscii c && (isAlphaNum c || c `elem` ("@._:+-" :: String))) text) $
      fail ("Invalid network namespace " ++ text)
    forM_ (M.toList s.links) $ \(peer, here) -> do
      case M.lookup peer spaces >>= M.lookup name . (.links) of
        Just there | peer /= name && here.ipv4 == there.ipv4 -> do
          when (here.ipv4 && not (isJust s.ipv4)) $ fail ("Missing IPv4 address for " ++ text)
          case (here.channel, there.channel) of
            (Nothing, Nothing) -> pure ()
            (Just a, Just b) | a.local == b.remote && a.remote == b.local -> pure ()
            _ -> fail "Missing return path for a reserved link address"
        _ -> fail ("Missing or inconsistent network link from " ++ text ++ " to " ++ peer.label)
    let links = connections spaces name
    distinct ("routing table in " ++ text) (map (.table) links)
    distinct ("device in " ++ text) (map (.local.nic) links ++ map (.nic) s.netdevs ++ [i.nic | i <- cfg.devices, i.namespace == name])
    let disjoint [] = pure ()
        disjoint (p : ps) = do
          when (any (intersects p) ps) (fail ("Overlapping publications in " ++ text))
          disjoint ps
    disjoint (concatMap (.remote.publish) links)
    let aliases = [(ip, p.listener, l.there) | l <- links, p <- l.remote.inbound, ip <- p.localAddresses]
    forM_ aliases $ \(ip, p, peer) -> do
      when (any (\(a, q, other) -> ip == a && p.proto == q.proto && overlap p.port q.port && peer /= other) aliases) $
        fail ("Ambiguous local address " ++ show ip ++ " in " ++ text)
      when (ip == IPv6 "::1") $ fail ("Use a socket proxy for ::1 in " ++ text ++ ": the kernel cannot route IPv6 loopback traffic onto a veth")
      when (family ip == V4 && not ((s.links M.! peer).ipv4)) $
        fail ("IPv4 local address on an IPv6-only link in " ++ text)
    let verify [] = pure ()
        verify ((r, l) : rs) = do
          let conflict (other, via) =
                collide r other
                  && (l.there, r.via, r.masquerade) /= (via.there, other.via, other.masquerade)
          when (any conflict rs) (fail ("Ambiguous routes to " ++ show r.destination ++ " in " ++ text))
          when (family (network r.destination) == V4 && not l.local.ipv4) $ fail ("IPv4 route on an IPv6-only link in " ++ text)
          verify rs
    verify (ordered links)
