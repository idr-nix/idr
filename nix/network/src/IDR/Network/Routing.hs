{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Keep directly attached routes in the main table. Separate policy tables
-- let two links carry the same CIDR for different kinds of traffic.
module IDR.Network.Routing (check, install, removeRoutes, publicationDevices) where

import Control.Monad (filterM, forM_, unless, when)
import Data.IP (IP)
import Data.List (isPrefixOf, isSuffixOf, nub, (\\))
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, mapMaybe, maybeToList)
import Data.Set qualified as Set
import IDR.Common.File (removeIfExists)
import IDR.Common.State (readSaved)
import IDR.Network.Config
import IDR.Network.Kernel hiding (ip)
import IDR.Network.Kernel qualified as K
import IDR.Network.Netlink (DeviceInfo (..), Devices, Path (..), inspect, protocolTag, routes)
import MAlonzo.Code.IDR.Network.Foreign qualified as Proof
import Numeric (showHex)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.Posix.Files (fileID, getFileStatus)
import Text.Read (readMaybe)

-- A rule is rendered both for iproute2 and for comparison with its
-- numeric dump. Tables and rules owned by other managers stay in place.
data Match = ByMark Int | ByRoute Route | ReturnUDP (Maybe Ports) | From IP | Direct String | Attached | Any

data Action = Lookup Int | Block | Skip | Jump Int | Next

data Rule = Rule Match Action

destinationText :: Prefix -> String
destinationText prefix
  | bits prefix == (if family address == V4 then 32 else 128) = show address
  | otherwise = show prefix
  where
    address = network prefix

to :: Route -> [String]
to r
  | bits r.destination == 0 = []
  | otherwise = ["to", destinationText r.destination]

match :: Bool -> Match -> [String]
match numeric selector = case selector of
  Direct destination -> ["to", destination]
  Attached -> []
  Any -> []
  ByMark n -> ["fwmark", "0x" ++ showHex n ""]
  From _ -> []
  ReturnUDP p -> proto UDP ++ concatMap (\range -> ["sport", portsText range]) (maybeToList p)
  ByRoute r ->
    to r ++ case r.traffic of
      All -> []
      Only t ports -> proto t ++ concatMap (\p -> ["dport", portsText p]) (maybeToList ports)
  where
    proto t = ["ipproto", if numeric then case t of TCP -> "ipproto-6"; UDP -> "ipproto-17" else protocol t]

render :: Bool -> Int -> Rule -> [String]
render numeric position (Rule selector action) =
  ["from", case selector of { From ip -> show ip; _ -> "all" }] ++ match numeric selector ++ case action of
    Block -> [if numeric then "7" else "unreachable"]
    Skip -> ["goto", show (position + 3)]
    Jump target -> ["goto", show target]
    Next -> ["nop"]
    Lookup table -> ["lookup", show table] ++ ["suppress_prefixlength" | attached] ++ ["0" | attached]
  where
    attached = case selector of Attached -> True; Direct _ -> True; _ -> False

policy :: Family -> Topology -> Name -> [Link] -> [Rule]
policy family' ns name links =
  pairs marks
    ++ [Rule (Direct destination) (Lookup 254) | not (null selectors && null udpReplies), destination <- direct]
    ++ pairs selectors
    ++ pairs udpReplies
    ++ [Rule Attached (Lookup 254) | not (null fallback)]
    ++ pairs fallback
    ++ [Rule Any Next | not (null fallback && null selectors)]
  where
    enabled l = family' == V6 || l.local.ipv4
    published = [(l, p) | l <- links, enabled l, l.local.symmetric, p <- l.local.publish, permits family' p]
    marks = [(ByMark table, table) | table <- nub [l.table | (l, _) <- published]]
    selectors = [(ByRoute r, l.table) | (r, l) <- ordered links, family (network r.destination) == family']
    us = ns M.! name
    -- Only the provider, attached networks and our direct paths take
    -- precedence over a selected gateway. Other main-table routes
    -- still take precedence over the source-address fallback.
    direct =
      nub $
        [destinationText prefix | prefix <- us.protected ++ us.mainTablePrefixes, family (network prefix) == family']
          ++ [p.target | l <- links, p <- paths ns l family', p.table == "254"]
    source = case family' of V4 -> us.ipv4; V6 -> Just us.ipv6
    -- A route must exist before the output hook can restore a conntrack
    -- mark. Wildcard UDP listeners can reply without selecting a source.
    udpReplies =
      [(ReturnUDP (Just p.target), l.table) | (l, p) <- published, p.listener.proto == UDP]
    fallback = [(From ip, l.table) | ip <- maybeToList source, (l, _) <- take 1 published]
    pairs entries = concat (Proof.rules () () lookupRoute denyRoute (map normalize entries))
    lookupRoute (before, m, t) = before ++ [Rule m (Lookup t)]
    denyRoute (_, m, _) = [Rule m Block]
    -- iproute2 rejects port 65535. Exclude the lower ports before
    -- the lookup/reject pair and jump directly to the next selector.
    normalize (selector, t) = case selector of
      ByRoute r
        | Only p (Just range) <- r.traffic,
          range.upper == 65535 ->
            high (\s -> ByRoute r {traffic = Only p s}) range
      ReturnUDP (Just range) | range.upper == 65535 -> high ReturnUDP range
      _ -> ([], selector, t)
      where
        high select range =
          ([Rule (select (Just (Ports 1 (range.lower - 1)))) Skip | range.lower > 1], select Nothing, t)

protocolID :: String
protocolID = show protocolTag

data Edit = Add Int Rule | Remove Int

type Installed = (Int, [String])

signature :: Int -> Rule -> Installed
signature i r = (i, render True i r ++ ["proto", protocolID])

-- Keep an incomplete policy out of the kernel's search path. A single
-- goto skips the entire range being changed. Its target is installed
-- first and removed last, so even an interrupted edit stays hidden.
replace :: Int -> [Installed] -> [Rule] -> [Edit]
replace start current wanted
  | current == desired = []
  | current == desired ++ [signature after (Rule Any Next)] = [Remove after]
  | otherwise = cleanup ++ update
  where
    gate = start - 1
    numbered = zip [start ..] wanted
    after = start + length wanted
    desired = map (uncurry signature) numbered
    -- Finish clearing an interrupted copy behind its existing guard.
    (cleanup, old) = case lookup gate current of
      Just ("from" : "all" : "goto" : target : _)
        | Just end <- readMaybe target ->
            ( [Remove i | (i, _) <- current, i /= gate, i /= end]
                ++ [Remove gate]
                ++ [Remove end | any ((== end) . fst) current],
              []
            )
      _ -> ([], current)
    stop = maximum (after : [i + 1 | (i, _) <- old])
    update
      | null wanted && null old = []
      | otherwise =
          [Add stop (Rule Any Next), Add gate (Rule Any (Jump stop))]
            ++ map (Remove . fst) old
            ++ map (uncurry Add) (reverse numbered)
            ++ [Remove gate, Remove stop]

-- The alternate copy carries traffic while the normal one is replaced.
-- A crash can leave either copy active. Use the live one until the other
-- is complete, even when a rollback requests a different policy.
edits :: [Installed] -> [Rule] -> [Edit]
edits own wanted
  | stable == final = replace 10000 shadow []
  | visible 10000 shadow || not (visible 20000 stable) || null wanted =
      replace 20000 stable wanted ++ replace 10000 shadow []
  | otherwise =
      replace 10000 shadow wanted ++ replace 20000 stable wanted ++ replace 10000 alternate []
  where
    (shadow, stable) = span ((< 19999) . fst) own
    final = zipWith signature [20000 ..] wanted
    alternate = zipWith signature [10000 ..] wanted
    visible start rows = all ((/= start - 1) . fst) rows && any (\(_, r) -> not ("nop" `elem` r)) rows

-- Both priority ranges need space for a guard and its target. Check
-- the static policy at build time and the temporary drain policy live.
checkSize :: [Rule] -> IO ()
checkSize wanted = when (length wanted > 9996) $ fail "Too many policy rules in one namespace"

check :: Config -> IO ()
check cfg = forM_ (M.keys cfg.namespaces) $ \name ->
  forM_ [V4, V6] $ \f -> checkSize (policy f cfg.namespaces name (connections cfg.namespaces name))

rules :: Namespace -> Family -> [Rule] -> IO ()
rules ns f wanted = do
  let key = "rules-" ++ digest ns.path ++ familyFlag f
  saved <- fromMaybe Set.empty <$> readSaved 1 (runtime </> key)
  -- Without a receipt or a desired rule there are no owned priorities.
  dump <- if Set.null saved && null wanted then pure [] else lines <$> feed ns ["ip", familyFlag f, "-N", "rule", "show"] ""
  let parse line = case words line of
        (position : rest) | ":" `isSuffixOf` position, Just i <- readMaybe (takeWhile (/= ':') position), i >= (9999 :: Int) && i < 30000 -> Just (i, filter (/= "[unresolved]") rest)
        _ -> Nothing
      seen = mapMaybe parse dump
      own = filter (`Set.member` saved) seen
      plan = edits own wanted
      intended = Set.fromList (own ++ [signature i rule | Add i rule <- plan])
      -- No jump may bypass another manager's rules, even temporarily.
      within low high = [i | (i, _) <- Set.toList intended, i >= low, i < high]
      range start end = [start .. maximum ((start - 1) : within start end)]
      occupied = Set.fromList (range 9999 19999 ++ range 19999 30000)
      conflict r = Set.member (fst r) occupied && Set.notMember r saved
      final = Set.fromList (zipWith signature [20000 ..] wanted)
      operation action i = [familyFlag f, "rule", action, "priority", show i, "protocol", protocolID]
  checkSize wanted
  when (any conflict seen) $ fail ("Another manager uses a network rule priority in " ++ ns.path)
  unless (null plan) $ do
    -- Record exact ownership before the first mutation.
    state key intended
    forM_ plan $ \case
      Add i rule -> K.ip ns (operation "add" i ++ render False i rule)
      Remove i -> K.ip ns (operation "del" i)
  unless (null plan && saved == final) $
    if null final then removeIfExists (runtime </> key) else state key final

paths :: Topology -> Link -> Family -> [Path]
paths spaces l f = concatMap ordinary (addresses spaces l) ++ concatMap channel (maybeToList l.local.channel)
  where
    via = l.local.nic.device
    ordinary (us, peer)
      | family us /= f = []
      | otherwise =
          Path "254" (show peer) via (Just (show us)) Nothing
            : [Path (show l.table) "default" via (Just (show us)) (Just (show peer)) | any (permits f) l.local.publish || any ((== f) . family . network . (.destination)) l.local.routes]
    channel c
      | family c.local /= f = []
      | otherwise =
          Path "254" (show c.remote) via (Just (show c.local)) Nothing
            : [Path "254" (show d) via (Just (show c.local)) (Just (show c.remote)) | d <- c.reaches]

pathArgs :: Family -> String -> Path -> [String]
pathArgs f action p =
  [familyFlag f, "route", action, p.target, "table", p.table, "proto", protocolID, "dev", p.nic]
    ++ concatMap (\ip -> ["via", ip, "onlink"]) (maybeToList p.gateway)
    ++ concatMap (\address -> ["src", address]) (maybeToList p.src)

-- Protocol numbers alone are not ownership. Only touch routes on our
-- veths. If one link is incomplete, keep its selectors (so lookups still
-- fail closed) but make no attempt to send packets on a namesake.
configure :: Namespace -> Devices -> [Device] -> Family -> [Path] -> [Rule] -> IO ()
configure ns devices usable f wanted policyRules = do
  let ours p = case M.lookup (Device p.nic) devices of
        Just d -> d.kind == "veth" && d.group == ownedGroup && "idr-network-" `isPrefixOf` d.alias
        Nothing -> False
  previous <- filter ours <$> routes ns devices f
  rules ns f policyRules
  let sameKey a b = a.table == b.table && a.target == b.target
  forM_ wanted $ \p -> when (Device p.nic `elem` usable && p `notElem` previous) $ do
    let action = if any (sameKey p) previous then "replace" else "add"
    K.ip ns (pathArgs f action p)
  forM_ previous $ \p -> unless (any (sameKey p) wanted) (K.ip ns (pathArgs f "del" p))

viaDevices :: Namespace -> End -> Maybe Device -> [Device]
viaDevices ns local via =
  local.nic : [d | isJust ns.public, d <- maybe (fromMaybe [] ns.uplinks) pure via]

publicationDevices :: Namespace -> End -> Family -> Publication -> [Device]
publicationDevices ns local f p
  | (f == V6 || local.ipv4) && permits f p = viaDevices ns local p.interface
  | otherwise = []

-- A request and its reply enter on opposite interfaces. Aggregate all
-- grants before releasing a setting shared by several links or drains.
transit :: Namespace -> Link -> [(Family, Device)]
transit ns l =
  [(family (network r.destination), nic) | r <- l.remote.routes, nic <- viaDevices ns l.local r.via]
    ++ [(f, nic) | f <- [V4, V6], (src, _) <- attachedSources l.local f, nic <- [src, l.local.nic]]
    ++ [(f, nic) | p <- l.remote.publish, f <- [V4, V6], nic <- publicationDevices ns l.local f p]
    ++ [(family (network p), nic) | c <- maybeToList l.remote.channel, p <- c.reaches, nic <- [l.local.nic, c.forwardDevice]]

-- Record only switches we turned on. A new interface can reuse a name,
-- so restore a sysctl only on the same namespace and interface index.
forwarding :: Namespace -> Devices -> [Link] -> IO ()
forwarding ns devices links = do
  inode <- fileID <$> getFileStatus ns.path
  let key = "forwarding-" ++ show inode
  saved <- fromMaybe [] <$> readSaved 1 (runtime </> key)
  perInterface <- doesFileExist "/proc/sys/net/ipv6/conf/all/force_forwarding"
  let setting :: Family -> DeviceInfo -> (String, Maybe Int)
      setting V4 d = ("net/ipv4/conf/" ++ d.nic.device ++ "/forwarding", Just d.index)
      setting V6 d
        | perInterface = ("net/ipv6/conf/" ++ d.nic.device ++ "/force_forwarding", Just d.index)
        | otherwise = ("net/ipv6/conf/all/forwarding", Nothing)
      wanted = nub [setting f d | (f, nic) <- concatMap (transit ns) links, Just d <- [M.lookup nic devices]]
      current = [setting f d | d <- M.elems devices, f <- [V4, V6]]
      disabled (path, _) = (== ["0"]) . words <$> feed ns ["sysctl", "-n", path] ""
  changes <- filterM disabled wanted
  let owned = nub (saved ++ changes)
      keep = filter (`elem` wanted) owned
  when (owned /= saved) (state key owned)
  forM_ changes $ \(path, _) -> run ns ["sysctl", "-qw", path ++ "=1"]
  forM_ (owned \\ keep) $ \s -> when (s `elem` current) (sysctl ns (fst s) "0")
  when (owned /= keep) $
    if null keep then removeIfExists (runtime </> key) else state key keep

install :: Topology -> Name -> IO ()
install ns name = do
  let here = ns M.! name
      links = connections ns name
  current <- inspect here
  let usable =
        [ l.local.nic
        | l <- links,
          Just d <- [M.lookup l.local.nic current],
          d.kind == "veth",
          d.group == ownedGroup,
          d.alias == l.owner,
          d.up
        ]
  unless (name == Name "root") $
    forwarding here current [l | l <- links, l.local.nic `elem` usable]
  forM_ [V4, V6] $ \f -> configure here current usable f (nub (concatMap (\l -> paths ns l f) links)) (policy f ns name links)

removeRoutes :: Namespace -> IO ()
removeRoutes ns = do
  current <- inspect ns
  forwarding ns current []
  forM_ [V4, V6] $ \f -> configure ns current [] f [] []
