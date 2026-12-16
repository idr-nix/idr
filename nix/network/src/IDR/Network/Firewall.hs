{-# LANGUAGE LambdaCase #-}

-- The network filter owns only the managed veth group. Custom accepts
-- run inside a selected link, after address validation. Routing grants
-- are checked again on the forwarding side, independent of the client.
module IDR.Network.Firewall
  ( Guarded,
    guardedName,
    tableNames,
    prepare,
    publish,
    check,
    retireTables,
    publications,
    UdpBinding (..),
    DatagramPolicy (..),
    UdpRoute (..),
    Closing,
  )
where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.IP (IP)
import Data.List (intercalate, isPrefixOf, maximumBy, nub, sortOn)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, mapMaybe, maybeToList)
import Data.Ord (comparing)
import GHC.Generics (Generic)
import IDR.Common.Process (tryChild)
import IDR.Common.State (decodeJson, readSaved)
import IDR.Netlink.Nft qualified as Nft
import IDR.Network.Config
import IDR.Network.Kernel hiding (ip)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Text.Read (readMaybe)

data Guarded = Guarded {guardedName :: Name, committedFilter :: Maybe Table}

af :: Family -> String
af V4 = "ip"
af V6 = "ip6"

match :: String -> IP -> String
match attr ip = unwords [af (family ip), attr, show ip]

ranges :: String -> [Prefix] -> String
ranges _ [] = "drop"
ranges attr xs@(first : _) = unwords [af (family (network first)), attr, "{", intercalate ", " (map show xs), "}"]

port :: Proto -> Ports -> String
port proto p = protocol proto ++ " dport " ++ portsText p

traffic :: Route -> String
traffic r =
  ranges "daddr" [r.destination] ++ case r.traffic of
    All -> ""
    Only proto Nothing -> " meta l4proto " ++ protocol proto
    Only proto (Just p) -> " " ++ port proto p

chain :: String -> [String] -> String
chain name rules = unlines (("chain " ++ name ++ " {") : rules ++ ["}"])

hook :: String -> String -> String -> [String] -> String
hook kind name priority rules = chain (kind ++ "_" ++ name) (("type " ++ kind ++ " hook " ++ name ++ " priority " ++ priority ++ "; policy accept;") : rules)

-- A provider with explicitly assigned uplinks only uses those uplinks.
-- A hardware selector narrows a publication to one device. An explicit
-- route may also use a private NIC outside the public uplink group.
devices :: Namespace -> String -> Maybe Device -> [String]
devices _ dir (Just d) = [dir ++ "name " ++ show d.device]
devices ns dir Nothing = case ns.uplinks of
  Nothing -> [dir ++ "name != \"lo\" " ++ dir ++ "group != " ++ ownedGroup]
  Just names -> [dir ++ "group 4271" | not (isJust ns.public)] ++ [dir ++ "name " ++ show d.device | d <- names]

allowSource :: Family -> Publication -> [String]
allowSource f p
  | not (permits f p) = []
  | null p.sources = [""]
  | otherwise = [ranges "saddr" valid]
  where
    valid = filter ((== f) . family . network) p.sources

original :: Proto -> Ports -> String
original proto p = "meta l4proto " ++ protocol proto ++ " ct original proto-dst " ++ portsText p

-- Publications that a receiver is losing, by publisher. It still accepts
-- the connections that they brought, but no new ones.
type Closing = M.Map Name [Publication]

input :: Topology -> [Publication] -> Link -> String
input topology closing l =
  chain ("in_" ++ show l.table) (["ct state invalid drop"] ++ reserved ++ concatMap local (addresses topology l) ++ ["counter reject with icmpx admin-prohibited"])
  where
    reserved = [unwords [match "saddr" c.remote, match "daddr" c.local, "accept"] | c <- maybeToList l.local.channel]
    local (us, peer) =
      [unwords [match "daddr" us, match "saddr" peer, "goto local_" ++ show l.table]]
        ++ concatMap (allow us "") l.local.publish
        ++ concatMap (allow us ("ct state established ct mark " ++ show l.table ++ " ")) closing
    allow us condition p =
      [ unwords [match "daddr" us, src, condition ++ original p.listener.proto p.target, "accept"]
      | src <- allowSource (family us) p
      ]

fromPeer :: Link -> String
fromPeer l =
  chain
    ("local_" ++ show l.table)
    (lines l.local.input ++ [original p.listener.proto p.listener.port ++ " accept" | p <- l.local.inbound] ++ ["counter reject with icmpx admin-prohibited"])

-- The initial lookup may select a loopback or uplink source. Only
-- locally redirected connections can use the link's source NAT.
aliases :: Link -> IP -> [(IP, Port)]
aliases l peer = [(a, p.listener) | p <- l.remote.inbound, a <- p.localAddresses, family a == family peer]

redirected :: IP -> IP -> Port -> String
redirected peer a p = unwords ["ct status dnat ct original", match "daddr" a, match "daddr" peer, port p.proto p.port]

output :: Topology -> Namespace -> Link -> String
output topology ns l =
  chain
    ("out_" ++ show l.table)
    (reserved ++ concatMap local (addresses topology l) ++ ["counter reject with icmpx admin-prohibited"])
  where
    reserved =
      [ unwords [match "saddr" c.local, dest, "accept"]
      | c <- maybeToList l.local.channel,
        dest <- match "daddr" c.remote : map (\p -> ranges "daddr" [p]) c.reaches
      ]
    local (us, peer) =
      [ranges "daddr" [r] ++ " reject" | r <- ns.protected, family (network r) == family us]
        ++ [unwords [redirected peer a p, "jump custom_" ++ show l.table] | (a, p) <- aliases l peer]
        ++ [redirected peer a p ++ " accept" | (a, p) <- aliases l peer]
        ++ [ unwords [match "saddr" us, "jump custom_" ++ show l.table],
             unwords [match "saddr" us, match "daddr" peer, "accept"]
           ]
        ++ [unwords [match "saddr" us, traffic r, "accept"] | r <- l.local.routes, family (network r.destination) == family us]

-- Managed veths are unnumbered. Translate attached clients to the
-- namespace address the peer checks. A route through the peer must
-- not grant clients the namespace's own access to services on it.
attached :: Topology -> Link -> [(String, IP)]
attached topology l =
  [ (unwords ["iifgroup !=", ownedGroup, "iifname", show nic.device, ranges "saddr" sources, "oifname", show l.local.nic.device, match "daddr !=" peer, traffic r], us)
  | (us, peer) <- addresses topology l,
    (nic, sources) <- attachedSources l.local (family us),
    r <- l.local.routes,
    family (network r.destination) == family us
  ]

forward :: Topology -> Namespace -> Link -> [String]
forward topology ns l =
  [selector ++ " accept" | (selector, _) <- attached topology l]
    ++ concat
      [ grant peer r
      | (_, peer) <- addresses topology l,
        r <- sortOn rank l.remote.routes,
        family peer == family (network r.destination)
      ]
    ++ [ unwords [iif, match "saddr" c.local, "oifname", show c.forwardDevice.device, ranges "daddr" [p], "accept"]
       | c <- maybeToList l.remote.channel,
         p <- c.reaches
       ]
    ++ [ unwords
           [ nic,
             "oifname",
             dev,
             "ct status dnat",
             original p.listener.proto p.listener.port,
             maybe "" (("ct original " ++) . match "daddr") p.address,
             match "daddr" peer,
             src,
             port p.listener.proto p.target,
             "accept"
           ]
       | (_, peer) <- addresses topology l,
         p <- l.remote.publish,
         src <- allowSource (family peer) p,
         nic <- devices ns "iif" p.interface
       ]
  where
    dev = show l.local.nic.device
    iif = "iifname " ++ dev
    -- A more general grant must not silently override a selector
    -- whose required egress device is unavailable.
    grant peer r =
      let selector = unwords [iif, match "saddr" peer, traffic r]
       in [unwords [selector, oif, "accept"] | oif <- devices ns "oif" r.via] ++ [selector ++ " drop"]

filterTable :: Topology -> Name -> [Link] -> [Device] -> Closing -> DatagramPolicy -> Table
filterTable topology name draining retiring closing policy =
  Table "inet" filterName $
    concatMap perLink links
      ++ uplinkFilter
      ++ outbound topology name policy
      -- Management listeners must work even when an unrelated receiver
      -- never becomes ready. Never publish a retained, draining selector.
      ++ management (ingress topology name (.early))
      ++ hook
        "filter"
        "input"
        "filter - 5"
        ( established "iif"
            ++ [inDev l ++ " goto in_" ++ show l.table | l <- links]
            ++ [incoming ++ " drop"]
            ++ uplinkRules
        )
      ++ hook
        "filter"
        "output"
        "filter - 5"
        ( established "oif"
            ++ ["oifname " ++ show l.local.nic.device ++ " goto out_" ++ show l.table | l <- links]
            ++ [outgoing ++ " reject"]
        )
      ++ hook
        "filter"
        "forward"
        "filter - 5"
        ( established "iif"
            ++ established "oif"
            ++ concatMap (forward topology ns) links
            ++ [incoming ++ " drop", outgoing ++ " drop"]
            ++ ["iifname " ++ show d.device ++ " drop" | isJust ns.public, d <- concat (maybeToList ns.uplinks)]
        )
      ++ authorizeHost
      ++ hook
        "filter"
        "prerouting"
        "mangle - 1"
        ( [inDev l ++ " ct direction original ct state new ct mark set " ++ show l.table | l <- symmetric]
            ++ [unwords [incoming, match "daddr" us, "ct direction original ct mark", show table, "meta mark set ct mark"] | us <- maybeToList ns.ipv4, table <- returnTables]
        )
      ++ hook
        "route"
        "output"
        "mangle - 1"
        ["ct direction reply ct mark " ++ show table ++ " meta mark set ct mark" | table <- returnTables]
  where
    ns = topology M.! name
    links = connections topology name
    management [] = ""
    management rules = hook "nat" "prerouting" "dstnat - 1" rules
    -- Match by name before networkd creates the device and by group
    -- while an obsolete assignment is waiting for retirement.
    uplinkRules
      | isJust ns.public =
          ["iifname " ++ show d.device ++ " goto uplink_input" | d <- concat (maybeToList ns.uplinks)]
            ++ ["iifname " ++ show d.device ++ " drop" | d <- retiring]
            ++ ["iifgroup " ++ assignedGroup ++ " goto uplink_input"]
      | otherwise = []
    uplinkFilter
      | null uplinkRules = ""
      | otherwise =
          chain
            "uplink_input"
            ( [ "ct state invalid drop",
                "ct state related accept",
                "ct state established ct direction reply accept",
                "ip6 hoplimit 255 icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept",
                "meta nfproto ipv4 udp sport 67 udp dport 68 accept",
                "meta nfproto ipv6 udp sport 547 udp dport 546 accept"
              ]
                ++ lines ns.uplinkInput
                ++ ["counter drop"]
            )
    -- Only the host firewalls consume the authorization mark. A private
    -- namespace can use packet marks for its own policy routing.
    authorizeHost
      | isJust ns.public = ""
      | otherwise =
          chain "input_authorized" ["type filter hook input priority filter - 4; policy accept;", incoming ++ " meta mark set 0x494452"]
            ++ chain "forward_authorized" ["type filter hook forward priority filter - 4; policy accept;", incoming ++ " meta mark set 0x494452", outgoing ++ " meta mark set 0x494452"]
    incoming = "iifgroup " ++ ownedGroup
    outgoing = "oifgroup " ++ ownedGroup
    inDev l = "iifname " ++ show l.local.nic.device
    symmetric = filter (\l -> l.local.symmetric && not (null l.local.publish)) links
    returnTables = nub (map (.table) symmetric ++ [d.table | d <- draining, d.here == name, d.local.symmetric])
    -- An active UDP sender can keep a withdrawn grant alive indefinitely.
    -- Check each original datagram against the current rules.
    established dir =
      [ dir ++ "group " ++ ownedGroup ++ " ct state established,related " ++ condition ++ " accept"
      | condition <- ["meta l4proto != udp", "ct direction reply"]
      ]
    perLink l = input topology (M.findWithDefault [] l.there closing) l ++ fromPeer l ++ output topology ns l ++ chain ("custom_" ++ show l.table) (lines l.local.output)

data UdpBinding = UdpBinding
  { source :: String,
    first :: Int,
    lastPort :: Int,
    mapping :: String,
    destinationAddress :: Maybe String,
    sourceRanges :: Maybe [Prefix]
  }
  deriving (Eq, Ord, Show, Generic)

instance ToJSON UdpBinding

instance FromJSON UdpBinding

data UdpRoute = UdpRoute
  { destination :: Prefix,
    portRange :: Maybe (Int, Int),
    translation :: Maybe [String]
  }
  deriving (Eq, Generic)

instance ToJSON UdpRoute

instance FromJSON UdpRoute

data DatagramPolicy = DatagramPolicy
  { bindings :: [UdpBinding],
    clients :: [String],
    reserved :: [(Int, Int)],
    selectors :: Maybe (M.Map String [UdpRoute]),
    localUDP :: Maybe [UdpBinding]
  }
  deriving (Eq, Generic)

instance ToJSON DatagramPolicy

instance FromJSON DatagramPolicy

publications :: Topology -> Name -> DatagramPolicy
publications ns name =
  let links = connections ns name
      owners =
        [ UdpBinding (show peer) p.listener.port.lower p.listener.port.upper (show p) (show <$> p.address) (Just p.sources)
        | l <- links,
          (_, peer) <- addresses ns l,
          p <- l.remote.publish,
          p.listener.proto == UDP,
          not (null (allowSource (family peer) p))
        ]
      localUDP =
        [ UdpBinding (show peer) p.port.lower p.port.upper (show (a, p)) (Just (show a)) Nothing
        | l <- links,
          (_, peer) <- addresses ns l,
          (a, p) <- aliases l peer,
          p.proto == UDP
        ]
      datagrams peer l =
        [ UdpRoute r.destination bounds (if r.masquerade then Just (devices (ns M.! name) "oif" r.via) else Nothing)
        | r <- sortOn rank l.remote.routes,
          family (network r.destination) == family peer,
          bounds <- case r.traffic of
            Only TCP _ -> []
            Only UDP (Just p) -> [Just (p.lower, p.upper)]
            _ -> [Nothing]
        ]
      policies =
        M.fromList
          [ (show peer, rules)
          | l <- links,
            (_, peer) <- addresses ns l,
            let rules = datagrams peer l,
            any (isJust . (.translation)) rules
          ]
   in DatagramPolicy owners (M.keys policies) [(p.lower, p.upper) | p <- (ns M.! name).reservedUDP] (Just policies) (Just localUDP)

-- Reserve published ports for their receiver, even if an unrelated client
-- sends first from the same UDP port. Keep the source port when possible.
udpRules :: DatagramPolicy -> Family -> [String]
udpRules policy f =
  -- Masquerade chooses the outgoing address after this chain. Never
  -- borrow a port shared with a different receiver on that family.
  [ unwords [match "saddr" peer, rule allowed]
  | (peer, ports) <- bindings,
    let others = [p | (other, p) <- bindings, other /= peer, overlap p ports],
    gap <- gaps ports.lower (sortOn (.lower) others),
    gap.lower <= ports.upper,
    let allowed = Ports gap.lower (min gap.upper ports.upper)
  ]
    ++ map (scope ++) (map rule free ++ [fallback])
  where
    scope = if f == V4 then "meta nfproto ipv4 " else "meta nfproto ipv6 "
    bindings = [(peer, Ports b.first b.lastPort) | b <- policy.bindings, Just peer <- [readMaybe b.source], family peer == f]
    occupied = map (uncurry Ports) policy.reserved ++ map snd bindings
    free = gaps 1 (sortOn (.lower) occupied)
    gaps i [] = [Ports i 65535 | i <= 65535]
    gaps i (x : xs) = [Ports i (x.lower - 1) | i < x.lower] ++ gaps (max i (x.upper + 1)) xs
    rule p = "udp sport " ++ portsText p ++ " masquerade to :" ++ portsText p
    fallback = case [Ports (max 1024 x.lower) x.upper | x <- free, x.upper >= 1024] of
      [] -> "drop"
      xs -> "meta l4proto udp masquerade to :" ++ portsText (maximumBy (comparing (\p -> p.upper - p.lower)) xs)

-- Applications may need a new outbound route or a transparent proxy
-- to start. Only the handoff of incoming connections waits for commit.
outbound :: Topology -> Name -> DatagramPolicy -> String
outbound topology name policy =
  hook
    "nat"
    "output"
    "dstnat"
    ( [unwords ["ip daddr", r.address, protocol r.proto, "dport", show r.port, "dnat ip to", r.address ++ ":" ++ show r.proxyPort] | r <- ns.redirects]
        ++ [unwords [match "daddr" a, port p.proto p.port, "dnat", af (family peer), "to", show peer] | l <- links, (_, peer) <- addresses topology l, (a, p) <- aliases l peer]
    )
    ++ chain "snat_udp" (concatMap (udpRules policy) [V4, V6])
    ++ chain "translate" ["meta l4proto udp jump snat_udp", "masquerade"]
    ++ hook
      "nat"
      "postrouting"
      "srcnat - 1"
      ( [ unwords [selector, "snat", af (family us), "to", show us]
        | l <- links,
          (selector, us) <- attached topology l
        ]
          ++ [unwords ["meta iif 0 oifname", show l.local.nic.device, redirected peer a p, "snat", af (family us), "to", show us] | l <- links, (us, peer) <- addresses topology l, (a, p) <- aliases l peer]
          ++ [ unwords ["iifname", show l.local.nic.device, match "saddr" peer, oif, traffic r, if r.masquerade then "goto translate" else "return"]
             | l <- links,
               (_, peer) <- addresses topology l,
               r <- sortOn rank l.remote.routes,
               family peer == family (network r.destination),
               oif <- devices ns "oif" r.via
             ]
          ++ [ unwords ["iifname", show l.local.nic.device, match "saddr" c.local, "oifname", show c.forwardDevice.device, ranges "daddr" [p], "masquerade"]
             | l <- links,
               c <- maybeToList l.remote.channel,
               p <- c.reaches
             ]
      )
  where
    ns = topology M.! name
    links = connections topology name

ingressTable :: Topology -> Name -> Table
ingressTable topology name = Table "inet" natName (hook "nat" "prerouting" "dstnat" (ingress topology name deferred))

ingress :: Topology -> Name -> (End -> [Publication]) -> [String]
ingress topology name published =
  [ unwords
      [ nic,
        "fib daddr type local",
        addr,
        src,
        port p.listener.proto p.listener.port,
        "dnat",
        af f,
        "to",
        target peer p
      ]
  | l <- links,
    (_, peer) <- addresses topology l,
    let f = family peer,
    p <- published l.remote,
    src <- allowSource f p,
    nic <- devices ns "iif" p.interface,
    let addr = maybe ("meta nfproto " ++ if f == V4 then "ipv4" else "ipv6") (match "daddr") p.address
  ]
  where
    ns = topology M.! name
    links = connections topology name
    target ip p
      | p.listener.port == p.target = show ip
      | family ip == V4 = show ip ++ ":" ++ portsText p.target
      | otherwise = "[" ++ show ip ++ "]:" ++ portsText p.target

type KeyPair = (String, String)

ident :: Table -> KeyPair
ident t = (t.familyName, t.name)

filterName, natName :: String
filterName = "idr_network"
natName = "idr_network_nat"

tableNames :: Namespace -> [String]
tableNames ns = filterName : natName : map (.name) ns.tables

marker :: String
marker = "idr-network-"

ruleset :: Table -> String
ruleset t =
  unlines
    [ "destroy table " ++ familyName ++ " " ++ name,
      "table " ++ familyName ++ " " ++ name ++ " {",
      "  comment " ++ show (marker ++ digest t.body),
      t.body,
      "}"
    ]
  where
    (familyName, name) = ident t

-- Run with the build machine's in-process kernel. No real interfaces or
-- privileges are available at build time.
check :: FilePath -> Config -> IO ()
check preload cfg =
  forM_ (M.toList cfg.namespaces) $ \(name, ns) -> do
    let rules = concatMap ruleset (filterTable cfg.namespaces name [] [] M.empty (publications cfg.namespaces name) : ingressTable cfg.namespaces name : ns.tables)
    (code, _, err) <- tryChild "env" ["LD_PRELOAD=" ++ preload, "nft", "--check", "--file", "-"] rules
    unless (code == ExitSuccess) $ fail (name.label ++ ": " ++ err)

owned :: Namespace -> IO (M.Map KeyPair String)
owned ns = do
  result <- Nft.tables ns.path >>= decodeJson "nft list tables" :: IO Object
  let inspectTable entry = do
        t <- field entry "table"
        f <- field t "family"
        name <- field t "name"
        pure ((f, name), value t "comment" "")
  pure (M.fromList (mapMaybe inspectTable (value result "nftables" [])))

-- The declared hash identifies ownership. The snapshot of the installed
-- rules (without counters and set elements) also detects drift within a
-- table without emptying live timeout sets on unrelated updates.
snapshot :: Namespace -> KeyPair -> IO String
snapshot ns key = digest <$> Nft.table ns.path key

apply :: Name -> Namespace -> [Table] -> [KeyPair] -> IO ()
apply owner ns tables keep = do
  old <- owned ns
  let key t = "table-" ++ digest (show (owner, ident t))
      remove = [k | (k, c) <- M.toList old, marker `isPrefixOf` c, k `notElem` keep, k `notElem` map ident tables]
      dropTable (f, t) = "destroy table " ++ f ++ " " ++ t ++ "\n"
  changed <- fmap concat . forM tables $ \t -> do
    let previous = M.lookup (ident t) old
    when (any (not . isPrefixOf marker) previous) $ fail ("Refusing to replace unowned table " ++ t.name)
    equal <-
      if previous /= Just (marker ++ digest t.body)
        then pure False
        else do
          expected <- readSaved 1 (runtime </> key t)
          actual <- snapshot ns (ident t)
          pure (expected == Just actual)
    pure [t | not equal]
  unless (null changed && null remove) $ do
    _ <- feed ns ["nft", "--file", "-"] (concatMap dropTable remove ++ concatMap ruleset changed)
    forM_ changed $ \t -> snapshot ns (ident t) >>= state (key t)

prepare :: [Topology] -> Topology -> [Link] -> Name -> DatagramPolicy -> DatagramPolicy -> Closing -> IO Guarded
prepare previous ns draining name before after closing = do
  let space = ns M.! name
      retiring = nub [d.nic | old <- previous, Just prior <- [M.lookup name old], prior.path == space.path, d <- prior.netdevs, d.nic `notElem` concat (maybeToList space.uplinks)]
      rules = filterTable ns name draining retiring closing
      changed = before.bindings /= after.bindings || before.reserved /= after.reserved
  apply name space (rules before : space.tables) [("inet", natName)]
  pure (Guarded name (if changed then Just (rules after) else Nothing))

-- Switch DNAT and ownership of masqueraded source ports atomically.
publish :: Topology -> Guarded -> IO ()
publish ns (Guarded name updated) = do
  let space = ns M.! name
  apply name space (ingressTable ns name : maybeToList updated) (("inet", filterName) : map ident space.tables)

retireTables :: Name -> Namespace -> IO ()
retireTables name ns = apply name ns [] []
