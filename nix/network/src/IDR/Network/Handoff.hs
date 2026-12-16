-- DNAT changes affect only new connections. Forget stale UDP mappings
-- after the switch. Retain a withdrawn TCP return path while it drains.
module IDR.Network.Handoff (checkReceiverAddresses, previousPublications, draining, prune, withdraw, releaseLinks, releaseConflicts, releaseFor, retire) where

import Control.Monad (forM, forM_, unless, void, when)
import Data.IP (IP (..), isMatchedTo)
import Data.List (find, nub, stripPrefix, (\\))
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, listToMaybe, mapMaybe)
import IDR.Common.NetworkNamespace qualified as Pin
import IDR.Common.Process (readChild)
import IDR.Network.Config hiding (Redirect (..))
import IDR.Network.Firewall qualified as Firewall
import IDR.Network.Kernel
import IDR.Network.Link qualified as Link
import IDR.Network.Netlink (inspect)
import IDR.Network.Routing qualified as Routing
import MAlonzo.Code.IDR.Network.Foreign qualified as Proof
import Text.Read (readMaybe)

selector :: String -> [String]
selector address = ["-f", if ':' `elem` address then "ipv6" else "ipv4"]

flows :: Namespace -> [String] -> IO [String]
flows ns args = lines <$> feed ns ("conntrack" : "-L" : args) ""

-- A changed port range can carry many calls. Submit the selectors together
-- so the last call doesn't wait for a process per connection. Batch deletes
-- also tolerate a connection expiring between the dump and the delete.
erase :: Namespace -> [String] -> [[String]] -> IO ()
erase _ _ [] = pure ()
erase ns filters rows =
  void $ feed ns ["conntrack", "-R", "-"] (unlines [unwords ("-D" : filters ++ fields) | fields <- rows])

udpTuples :: Namespace -> [String] -> IO [(String, (IP, IP, Int))]
udpTuples ns filters = flows ns filters >>= mapM (\row -> (row,) <$> originalTuple row)

exact :: String -> (IP, IP, Int) -> IO [String]
exact row (src, dst, port) = do
  srcPort <- maybe (fail "Missing UDP source port") pure (tupleField "sport=" row :: Maybe Int)
  pure ["--orig-src", show src, "--orig-dst", show dst, "--orig-port-src", show srcPort, "--orig-port-dst", show port]

-- conntrack prints the original tuple before the reply tuple.
ports :: Bool -> String -> Maybe Int
ports reply row = case mapMaybe (stripPrefix "dport=") (words row) of
  a : b : _ -> readMaybe (if reply then b else a)
  _ -> Nothing

prune :: Namespace -> Maybe Firewall.DatagramPolicy -> Firewall.DatagramPolicy -> IO ()
prune _ Nothing _ = pure ()
prune ns (Just previous) current = do
  let owns n binding = n >= binding.first && n <= binding.lastPort
      -- Local aliases also own DNAT mappings, but don't reserve any
      -- source ports for traffic masqueraded on the public uplink.
      mappings policy = policy.bindings ++ maybe [] id policy.localUDP
      by address policy = filter (\b -> b.source == address) (mappings policy)
      stale address (src, dst, port) =
        any
          ( \b ->
              owns port b
                && all (== show dst) b.destinationAddress
                && all (\ranges -> null ranges || any (contains src) ranges) b.sourceRanges
                && all ((/= b.mapping) . (.mapping)) (by address current)
          )
          (by address previous)
      restricted address p policy =
        any (\(a, b) -> p >= a && p <= b) policy.reserved
          || any (\b -> owns p b && b.source /= address && selector b.source == selector address) policy.bindings
      reserved address p = restricted address p current && not (restricted address p previous)
      restored address p =
        not (restricted address p current)
          && any (\b -> b.source == address && owns p b) current.bindings
          && (restricted address p previous || not (any (\b -> b.source == address && owns p b) previous.bindings))
  forM_ (nub (map (.source) (mappings previous))) $ \a -> when (by a previous /= by a current) $ do
    let dnat = selector a ++ ["-p", "udp", "--reply-src", a, "--dst-nat"]
    tuples <- udpTuples ns dnat
    let changed = filter (stale a . snd) tuples
        retained port = any (owns port) (by a current)
        moved = nub [port | (_, (_, _, port)) <- changed, not (retained port)]
    -- Shared ports need exact selectors to preserve other publications.
    shared <- sequence [exact row t | (row, t@(_, _, port)) <- changed, retained port]
    erase ns dnat ([["--orig-port-dst", show port] | port <- moved] ++ shared)
  -- A peer can keep other masqueraded routes while one destination
  -- changes. Compare the first matching rule, in firewall order.
  forM_ (nub (previous.clients ++ current.clients)) $ \a -> do
    let rules policy = policy.selectors >>= M.lookup a
        udp = selector a ++ ["-p", "udp", "--orig-src", a]
        snat = udp ++ ["--src-nat"]
        legacy = previous.selectors == Nothing && elem a previous.clients
    when (rules previous /= rules current || legacy) $ do
      outgoing <- udpTuples ns (if legacy then snat else udp)
      let changed (_, dst, port) =
            let translation policy = do
                  candidates <- rules policy
                  rule <- find (\r -> contains dst r.destination && all (\(lo, hi) -> lo <= port && port <= hi) r.portRange) candidates
                  rule.translation
             in if legacy then translation current == Nothing else translation previous /= translation current
      selected <- mapM (uncurry exact) (filter (changed . snd) outgoing)
      erase ns (selector a ++ ["-p", "udp"]) selected
    when (elem a previous.clients && elem a current.clients) $ do
      outgoing <- flows ns snat
      -- A sender active during handoff can still have a temporary port.
      let shifted = [(src, dst) | row <- outgoing, Just src <- [tupleField "sport=" row], Just dst <- [ports True row], src /= dst, restored a src]
          claimed = filter (reserved a) (nub (mapMaybe (ports True) outgoing))
      erase ns snat $
        [["--reply-port-dst", show p] | p <- claimed]
          ++ [["--orig-port-src", show src, "--reply-port-dst", show dst] | (src, dst) <- nub shifted]

-- The receiver tracks direction independently of the publisher. After DNAT
-- moves, a gateway can still send over an outbound route. Keep the old
-- flows working while deleting them, but disallow new ones so only an
-- outbound packet can establish the new direction.
withdraw :: Topology -> Topology -> Name -> (Firewall.Closing -> IO a) -> IO ()
withdraw staged active name close = do
  let receiver = active M.! name
      affected =
        [ (l, us, peer, before, after)
        | l <- connections staged name,
          l.local.symmetric,
          (us, peer) <- addresses staged l,
          let udp = filter (\p -> p.listener.proto == UDP && permits (family us) p)
              before = udp l.local.publish
              after = maybe [] (udp . (.publish)) (M.lookup l.there receiver.links),
          any (`notElem` after) before
        ]
  pending <- forM affected $ \(l, us, peer, before, after) -> do
    let filters = selector (show us) ++ ["-p", "udp", "--mark", show l.table]
        withdrawn (src, _, port) =
          let accepts p = p.target.lower <= port && port <= p.target.upper && (null p.sources || any (contains src) p.sources)
           in src /= peer && any accepts before && not (any accepts after)
    incoming <- udpTuples receiver (filters ++ ["--orig-dst", show us])
    selected <- mapM (uncurry exact) (filter (withdrawn . snd) incoming)
    pure (l.there, before \\ after, map (filters ++) selected)
  let closing = M.fromListWith (++) [(peer, ps) | (peer, ps, rows) <- pending, not (null rows)]
  unless (M.null closing) $ do
    void (close (M.map nub closing))
    erase receiver [] (concat [rows | (_, _, rows) <- pending])
  void (close M.empty)

gone :: Topology -> Link -> Bool
gone active link = (M.lookup link.here active >>= M.lookup link.there . (.links)) == Nothing

sameNamespace :: Topology -> Name -> Namespace -> Bool
sameNamespace active name old = fmap (.path) (M.lookup name active) == Just old.path

previousPublications :: Topology -> Topology -> [Link]
previousPublications active old =
  [ l
  | (name, ns) <- M.toList old,
    sameNamespace active name ns,
    l <- connections old name,
    not (null l.local.publish),
    sameNamespace active l.there (old M.! l.there)
  ]

-- A link can retain a withdrawn family, but has only one receiver
-- address per family. A stale journal may also describe a failed switch
-- or a publication that has already finished draining.
checkReceiverAddresses :: Topology -> Maybe String -> Config -> IO ()
checkReceiverAddresses active applied old =
  forM_ (previousPublications active old.namespaces) $ \l -> do
    let receiver = active M.! l.here
        replacement V4 = receiver.ipv4
        replacement V6 = Just receiver.ipv6
    forM_ (addresses old.namespaces l) $ \(address, _) -> do
      let f = family address
          reused = f == V4 && any ((== Just address) . (.ipv4)) (M.delete l.here active)
      when (any (permits f) l.local.publish && (reused || any (/= address) (replacement f))) $ do
        busy <- if applied == Just old.generation then pure True else not . null <$> openTCP (old.namespaces M.! l.there) (show address)
        when busy $
          fail ("Cannot replace published address " ++ show address ++ " of " ++ l.here.label ++ ". Withdraw its publications and let TCP connections drain first.")

openTCP :: Namespace -> String -> IO [String]
openTCP publisher a = do
  rows <- flows publisher (selector a ++ ["-p", "tcp", "--reply-src", a, "--dst-nat"])
  pure [r | r <- rows, not (any (`elem` words r) ["TIME_WAIT", "CLOSE"])]

-- Conntrack has the original addresses and port, but no ingress NIC.
-- If two NICs share that tuple, keep both until the last flow closes.
tupleField :: (Read a) => String -> String -> Maybe a
tupleField prefix row = listToMaybe (mapMaybe (stripPrefix prefix) (words row)) >>= readMaybe

originalTuple :: String -> IO (IP, IP, Int)
originalTuple row = case (tupleField "src=" row, tupleField "dst=" row, ports False row) of
  (Just src, Just dst, Just port) -> pure (src, dst, port)
  _ -> fail "Cannot identify the original connection"

contains :: IP -> Prefix -> Bool
contains (IPv4 a) (V4Range r) = a `isMatchedTo` r
contains (IPv6 a) (V6Range r) = a `isMatchedTo` r
contains _ _ = False

matches :: Publication -> (IP, IP, Int) -> Bool
matches p (src, dst, port) =
  all (== dst) p.address
    && p.listener.port.lower <= port
    && port <= p.listener.port.upper
    && (null p.sources || any (contains src) p.sources)

-- The old topology is recorded before preparing the new one. This makes
-- retirement repeatable if the daemon dies on either side of the switch.
draining :: Topology -> Topology -> IO [Link]
draining active old = fmap catMaybes . forM (previousPublications active old) $ \l -> do
  pending <- concat <$> mapM (busy l . fst) (addresses old l)
  let ipv4 = any (permits V4) pending
      local = l.local {publish = pending, ipv4 = ipv4}
      remote = l.remote {publish = [], ipv4 = ipv4}
  pure (if null pending then Nothing else Just (mkLink l.here l.there local remote))
  where
    busy l address = do
      let publisher = old M.! l.there
          current = active M.! l.there
          required = Routing.publicationDevices publisher l.remote (family address)
          kept tuple = case M.lookup l.here current.links of
            Nothing -> []
            Just e ->
              concat
                [ Routing.publicationDevices current e (family address) p
                | p <- ((active M.! l.here).links M.! l.there).publish,
                  p.listener.proto == TCP,
                  matches p tuple
                ]
          pending p tuple = matches p tuple && any (`notElem` kept tuple) (required p)
          candidates = [p | p <- l.local.publish, p.listener.proto == TCP, not (null (required p))]
      if null candidates
        then pure []
        else do
          live <- openTCP publisher (show address) >>= mapM originalTuple
          -- One matching destination pins the family for routing. Draining
          -- entries are never used to install new DNAT rules.
          pure [p {address = Just dst} | p <- candidates, Just (_, dst, _) <- [find (pending p) live]]

exists :: Namespace -> IO Bool
exists ns = maybe (pure True) Pin.restore (pin ns)

-- A replacement provider reuses the peer's device name. Disconnect
-- from the old side, which can never contain the replacement pair.
releaseLinks :: Topology -> Topology -> Name -> IO ()
releaseLinks active old name = forM_ (M.lookup name old) $ \ns ->
  unless (sameNamespace active name ns) $ do
    present <- exists ns
    when present $ forM_ (connections old name) $ \l ->
      when (sameNamespace active l.there (old M.! l.there) && not (gone active l)) $
        Link.disconnect old l

unused :: Topology -> Name -> Namespace -> IO ()
unused active name ns = unless (M.member name active) $ do
  available <- exists ns
  when available $ forM_ (pin ns) $ \p -> do
    Pin.create p
    clients <- lines <$> readChild "ip" ["netns", "pids", drop (length ("/run/netns/" :: String)) p.publicName]
    unless (Proof.retire True (M.member name active) (not (null clients))) $
      fail ("Waiting for clients of " ++ name.label)

detach :: Maybe Config -> Config -> Interface -> IO ()
detach current old d = do
  let ns = old.namespaces
  case d.origin of
    Hardware _ -> do
      Link.finishRelease (ns M.! Name "root") "0" d
      forM_ (current >>= M.lookup (Name "physical") . (.namespaces)) $ \dest -> do
        present <- exists dest
        when present (Link.finishRelease dest "4271" d)
    Virtual {} -> do
      let uplink = M.findWithDefault (ns M.! Name "root") (Name "physical") ns
      present <- exists uplink
      when present (Link.removeStaged uplink d)
  available <- exists (ns M.! d.namespace)
  when available (Link.detach ns current d)

-- A dedicated NIC still assigned elsewhere must transfer directly.
-- Returning it to the host would briefly expose it as an uplink.
transferring :: Config -> Interface -> Bool
transferring cfg old = case old.origin of
  Hardware _ -> any ((== old.origin) . (.origin)) cfg.devices
  Virtual {} -> False

-- Reclaim a name before either manager tries to create its replacement.
-- Networkd starts after preparation, including on rollback.
releaseConflicts :: Config -> Config -> Name -> IO ()
releaseConflicts cfg old name = forM_ (M.lookup name old.namespaces) $ \ns ->
  when (sameNamespace cfg.namespaces name ns) $ do
    let assigned = [d.nic | d <- cfg.devices, d.namespace == name]
        desired = (cfg.namespaces M.! name).netdevs
        managed = map (.nic) desired
        conflicts = [d | d <- ns.netdevs, d `notElem` desired, d.nic `elem` (assigned ++ managed)]
    unless (null conflicts) (Link.retireNetdevs ns conflicts)
    forM_ old.devices $ \d ->
      when (d.namespace == name && d.nic `elem` managed && not (transferring cfg d)) (detach (Just cfg) old d)

releaseParent :: Config -> Device -> Config -> IO ()
releaseParent cfg parent plan =
  forM_ [d | d <- plan.devices, Hardware _ <- [d.origin], not (transferring cfg d)] $ \d -> do
    let source = plan.namespaces M.! d.namespace
    present <- exists source
    when present $ do
      devices <- inspect source
      when ((Link.hardwareDevice d devices >>= Link.originalDevice d) == Just parent) $ do
        unused cfg.namespaces d.namespace source
        Link.detach plan.namespaces (Just cfg) d

-- A rename, a move or a change of virtual interface mode needs the old
-- assignment released before the new user can start. Other retirements
-- wait for the switch to finish.
releaseFor :: Config -> [Config] -> Interface -> IO ()
releaseFor cfg previous new = do
  case new.origin of
    Virtual parent _ _ -> mapM_ (releaseParent cfg parent) previous
    Hardware _ -> pure ()
  let changed plan old = identity old /= identity new || not (sameNamespace cfg.namespaces old.namespace (plan.namespaces M.! old.namespace))
      previousDevices = [(plan, old) | plan <- previous, old <- plan.devices, changed plan old]
  forM_ previousDevices $ \(plan, old) ->
    when (incompatible old.origin new.origin || ((old.namespace, old.nic) == (new.namespace, new.nic) && old.origin /= new.origin)) $ do
      let source = plan.namespaces M.! old.namespace
      unused cfg.namespaces old.namespace source
      if transferring cfg old
        then do
          present <- exists source
          when present (Link.stage source old)
        else detach (Just cfg) plan old
  case new.origin of
    Virtual {} -> pure ()
    Hardware _ -> forM_ previousDevices $ \(plan, old) -> when (old.origin == new.origin) $ do
      let source = plan.namespaces M.! old.namespace
      unused cfg.namespaces old.namespace source
      present <- exists source
      when present (Link.transfer source old (cfg.namespaces M.! new.namespace) new)

retire :: Maybe Config -> Config -> [Link] -> IO ()
retire current old drainingLinks = do
  let spaces = old.namespaces
      active = M.filterWithKey (sameNamespace spaces) (maybe M.empty (.namespaces) current)
      devices = maybe [] (.devices) current
      gonePairs = [l | n <- M.keys spaces, l <- connections spaces n, l.here < l.there, gone active l]
  forM_ (M.toList (M.difference spaces active)) $ uncurry (unused active)
  forM_ (M.toList spaces) $ \(name, ns) -> do
    let removed = ns.netdevs \\ maybe [] (.netdevs) (M.lookup name active)
    unless (null removed) $ do
      present <- exists ns
      when present (Link.retireNetdevs ns removed)
  forM_ [d | d <- old.devices, M.notMember d.namespace active || identity d `notElem` map identity devices] (detach current old)
  forM_ gonePairs $ \l -> do
    let busy = any (\other -> l.owner == other.owner) drainingLinks
    a <- exists (spaces M.! l.here)
    b <- exists (spaces M.! l.there)
    when (a && b && not busy) (Link.disconnect spaces l)
  forM_ (M.toList (M.difference spaces active)) $ \(name, ns) -> do
    available <- exists ns
    when available $ do
      Routing.removeRoutes ns
      Link.clear ns
      Firewall.retireTables name ns
      forM_ (pin ns) Pin.remove
