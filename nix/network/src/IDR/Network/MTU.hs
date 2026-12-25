{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Network.MTU (Tracker, withTracker, reconcile, retire, Stats, stats, metrics) where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, link, replicateConcurrently_, withAsync)
import Control.Concurrent.STM
import Control.Monad (forM, forM_, forever, guard, replicateM_, unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON, Value (..), defaultOptions, genericParseJSON, withObject)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as B
import Data.Either (isLeft, partitionEithers)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IP (IP (..), addr, makeAddrRange)
import Data.List (partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as S
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.Log (trySync)
import IDR.Common.NetworkNamespace qualified as NS
import IDR.Netlink qualified as NL
import IDR.Network.Config hiding (addresses, identity)
import IDR.Network.Connectivity (Published (..), Selection (..), Selections, rebase)
import IDR.Network.Kernel (familyFlag, feed)
import IDR.Network.Kernel qualified as K
import IDR.Network.Netlink (DeviceInfo (..), Devices, inspect, protocolTag)
import IDR.Network.Probe qualified as Probe
import IDR.Network.WireGuard qualified as WG
import MAlonzo.Code.IDR.Network.Foreign qualified as Proof
import System.IO.Error (catchIOError, tryIOError)
import System.Posix.Files (fileID, getFileStatus)
import System.Posix.Types (FileID)
import UnliftIO.Async (pooledForConcurrentlyN)

-- The entire identity must still match when an asynchronous probe finishes.
-- A peer can roam without a change to its public key or its allowed IPs.
data Path = Path
  { namespaceID :: FileID,
    index :: Int,
    key :: B.ByteString,
    -- Where the packets go, and the bytes added to them on the way.
    endpoint :: WG.Endpoint,
    overhead :: Int,
    transport :: WG.Transport,
    source :: Maybe IP,
    upper :: Int
  }
  deriving (Eq)

-- Queue responders first so a large set of silent peers cannot hold
-- up rechecking a working path after an uplink change.
data Reply = Answered | Untried | Unanswered deriving (Eq, Ord)

data Sample = Sample
  { path :: Path,
    cap :: Maybe Int,
    sent :: Maybe Word64,
    awaitingRx :: Maybe Word64,
    active :: Bool,
    due :: Double,
    interval :: Double,
    reply :: Reply,
    probing :: Bool
  }

-- Keep the peer's cap separate from a temporarily smaller kernel ceiling.
effectiveMTU :: Sample -> Int
effectiveMTU s = maybe s.path.upper (min s.path.upper) s.cap

type Samples = Map WireGuardMTU (Map IP Sample)

data Batch = Batch
  { target :: WireGuardMTU,
    namespacePath :: FilePath,
    namespaceID :: FileID,
    stamp :: Double,
    destinations :: TVar [IP]
  }

data Tracker = Tracker
  { samples :: TVar Samples,
    queue :: TQueue Batch,
    counts :: TVar Stats,
    transportsByNamespace :: IORef (Map Name Routes),
    -- The published paths that each interface follows.
    followed :: IORef (Map WireGuardMTU Selections)
  }

data Stats = Stats
  { devices :: Int,
    lookups :: Int,
    changes :: Int,
    switches :: Int,
    rounds :: Int,
    inconclusive :: Int,
    probeSeconds :: Double,
    answeredSeconds :: Double,
    pending :: Int
  }
  deriving (Generic, ToJSON)

-- Prepare runs the new CLI before the daemon is restarted. An older
-- daemon's report has no count of endpoint switches yet.
instance FromJSON Stats where
  parseJSON = withObject "WireGuard MTU statistics" $ \fields ->
    genericParseJSON defaultOptions (Object (KM.union fields (KM.singleton "switches" (Number 0))))

stats :: Tracker -> IO Stats
stats tracker = readTVarIO tracker.counts

metrics :: Maybe (Map String String) -> Stats -> [String]
metrics errors s =
  concat
    [ counter "device_reads" "WireGuard device inventories read." s.devices,
      counter "route_lookups" "Transport route lookups requested." s.lookups,
      counter "route_changes" "Per-destination route changes applied." s.changes,
      counter "endpoint_switches" "Peers moved to another stable address of their machine." s.switches,
      counter "probe_rounds" "Completed MTU probe rounds." s.rounds,
      counter "inconclusive" "Probe rounds without a usable response." s.inconclusive,
      counter "probe_seconds" "Time spent in completed probe rounds including queue time." s.probeSeconds,
      counter "answered_rounds" "Probe rounds that established a usable MTU." (s.rounds - s.inconclusive),
      counter "answered_seconds" "Time spent in answered probe rounds including queue time." s.answeredSeconds,
      series "gauge" "pending" "Queued and running probe rounds." (show s.pending),
      series "gauge" "errors" "Unresolved WireGuard MTU configuration and cleanup errors." (show (maybe 0 M.size errors))
    ]
  where
    counter name help = series "counter" (name ++ "_total") help . show
    series kind name help value =
      let metric = "idr_network_wireguard_mtu_" ++ name
       in ["# HELP " ++ metric ++ " " ++ help, "# TYPE " ++ metric ++ " " ++ kind, metric ++ " " ++ value]

probeWorkers :: Int
probeWorkers = 8

withTracker :: (Name -> IO ()) -> (Tracker -> IO a) -> IO a
withTracker wake use = do
  tracker <- Tracker <$> newTVarIO M.empty <*> newTQueueIO <*> newTVarIO (Stats 0 0 0 0 0 0 0 0 0) <*> newIORef M.empty <*> newIORef M.empty
  let run = do
        void (atomically (peekTQueue tracker.queue))
        replicateConcurrently_ probeWorkers (worker tracker wake)
  withAsync run $ \a -> link a >> use tracker

worker :: Tracker -> (Name -> IO ()) -> IO ()
worker tracker wake = forever $ do
  batch <- atomically (readTQueue tracker.queue)
  let checkPin path = do
        inode <- fileID <$> getFileStatus path
        unless (inode == batch.namespaceID) (fail "WireGuard namespace replaced")
      -- Keep the bound thread for a burst of fast replies. If another
      -- interface is waiting, yield after one slow round or 250 ms.
      yieldToWaiters = do
        waiting <- not <$> isEmptyTQueue tracker.queue
        remaining <- readTVar batch.destinations
        when (waiting && not (null remaining)) (writeTQueue tracker.queue batch)
        pure waiting
      drain deadline = do
        next <- atomically $ stateTVar batch.destinations $ \case
          [] -> (Nothing, [])
          dst : rest -> (Just dst, rest)
        forM_ next $ \dst -> do
          probe tracker wake batch dst
          checkPin batch.namespacePath
          now <- getMonotonicTime
          yielded <- if now >= deadline then atomically yieldToWaiters else pure False
          unless yielded (drain deadline)
  result <- tryIOError $ NL.inNamespace batch.namespacePath $ do
    checkPin "/proc/thread-self/ns/net"
    started <- getMonotonicTime
    drain (started + 0.25)
  -- Failed entry or a replaced pin cancels unstarted probes. A new
  -- snapshot can already have scheduled work for the same destination.
  when (isLeft result) $ atomically $ do
    dropped <- swapTVar batch.destinations []
    unless (null dropped) $ do
      let cancel sample
            | sample.probing && sample.due == batch.stamp = sample {probing = False, due = 0}
            | otherwise = sample
      modifyTVar' tracker.samples (M.adjust (M.map cancel) batch.target)
      modifyTVar' tracker.counts (\s -> s {pending = s.pending - length dropped})

probe :: Tracker -> (Name -> IO ()) -> Batch -> IP -> IO ()
probe tracker wake batch dst = do
  let target = batch.target
      stamp = batch.stamp
      current table = do
        sample <- M.lookup target table >>= M.lookup dst
        guard (sample.probing && sample.due == stamp && sample.path.namespaceID == batch.namespaceID)
        pure sample
  job <- current <$> readTVarIO tracker.samples
  unless (isJust job) $ atomically $ modifyTVar' tracker.counts (\s -> s {pending = s.pending - 1})
  forM_ job $ \sample -> do
    -- A disabled echo responder or a vanished interface is inconclusive.
    let currentMTU = effectiveMTU sample
    result <- trySync (Probe.measure sample.path.index dst currentMTU sample.path.upper)
    now <- getMonotonicTime
    let measured = either (const Nothing) id result
        limit = fromMaybe currentMTU measured
        cap = case measured of
          Just size
            | size < sample.path.upper -> Just size
            | Just old <- sample.cap, size > old -> Nothing
          _ -> sample.cap
        -- A staged increase must finish on the new route.
        staged = limit /= currentMTU && limit == sample.path.upper - 16 && currentMTU < sample.path.upper
        -- An unanswered peer or a persistently smaller path can cost
        -- several timeouts. Recheck a changed limit after one minute.
        delay
          | isNothing measured || (limit == currentMTU && limit < sample.path.upper) = min 1800 (max 60 (2 * sample.interval))
          | otherwise = 60
        reply = if isJust measured then Answered else Unanswered
        elapsed = now - stamp
        done = sample {cap, sent = Nothing, active = False, due = if staged then 0 else now + delay, interval = delay, reply, probing = False}
    changed <- atomically $ do
      modifyTVar' tracker.counts $ \s ->
        s
          { rounds = s.rounds + 1,
            inconclusive = s.inconclusive + fromEnum (reply == Unanswered),
            probeSeconds = s.probeSeconds + elapsed,
            answeredSeconds = if reply == Answered then s.answeredSeconds + elapsed else s.answeredSeconds,
            pending = s.pending - 1
          }
      table <- readTVar tracker.samples
      case current table of
        Nothing -> pure False
        Just _ -> do
          writeTVar tracker.samples (M.adjust (M.insert dst done) target table)
          pure (limit /= currentMTU)
    when changed (wake target.namespace)

-- A private, more specific route lets two peers of one interface use
-- different sizes. Leave the underlying route and its owner alone.
data Override = Override {source :: Maybe IP, mtu :: Int} deriving (Eq)

hostBits :: IP -> Int
hostBits IPv4 {} = 32
hostBits IPv6 {} = 128

owned :: Int -> NL.Route -> Maybe (IP, Override)
owned index r = do
  guard (r.table == 254 && r.output == Just index && r.protocol == protocolTag && r.metric == Just 1 && r.direct && r.unicast)
  dst <- r.destination
  guard (r.prefixLength == hostBits dst)
  (dst,) . Override r.preferredSource <$> r.mtu

-- Linux raises unlocked IPv6 route MTUs equal to the link MTU and
-- clamps larger ones when the link changes. Only our overrides can
-- be restored, so respect other owners' limits in every table.
readRoutes :: IO ([NL.Route], Map Int Int)
readRoutes = NL.withRoute $ \sock -> do
  v4 <- NL.routeTable sock NL.ipv4 (const True)
  v6 <- NL.routeTable sock NL.ipv6 (const True)
  let limits =
        M.fromListWith
          max
          [ (index, mtu)
          | r <- v6,
            Just index <- [r.output],
            Just mtu <- [r.mtu],
            not r.mtuLocked,
            isNothing (owned index r)
          ]
  pure (v4 ++ v6, limits)

keepDeviceMTU :: Map Int Int -> DeviceInfo -> WireGuardMTU -> Bool
keepDeviceMTU limits d target = case M.lookup d.index limits of
  Nothing -> False
  Just mtu -> mtu >= d.mtu || mtu > fromMaybe d.mtu target.fallbackMTU

-- Index the main table once. Only refine an existing unambiguous direct
-- route, never override a more specific route to a different interface.
baseRoute :: Int -> [NL.Route] -> IP -> Maybe NL.Route
baseRoute index routes = lookupHost
  where
    entries =
      [ ((r.prefixLength, dst), (fromMaybe 0 r.metric, Just r))
      | r <- routes,
        r.table == 254,
        Just dst <- [r.destination],
        not (isJust (owned index r))
      ]
    best a@(i, _) b@(j, _) = case compare i j of
      LT -> a
      GT -> b
      EQ -> (i, Nothing)
    table = M.fromListWith best entries
    lengths = S.toDescList (S.fromList [i | ((i, _), _) <- entries])
    mask (IPv4 ip) n = IPv4 (addr (makeAddrRange ip n))
    mask (IPv6 ip) n = IPv6 (addr (makeAddrRange ip n))
    lookupHost ip = do
      (metric, route) <- listToMaybe [entry | n <- lengths, n <= hostBits ip, Just entry <- [M.lookup (n, mask ip n) table]]
      r <- route
      guard (r.unicast && r.direct && r.output == Just index)
      guard (r.prefixLength < hostBits ip || metric > 1)
      pure r

data Snapshot = Snapshot
  { target :: WireGuardMTU,
    namespaceID :: FileID,
    device :: DeviceInfo,
    fixedMTU :: Bool,
    previous :: Map IP Override,
    peers :: Map IP WG.Peer,
    -- Peers whose endpoint is not the selected address of their machine.
    moves :: Map B.ByteString (WG.Peer, IP),
    bases :: Map IP NL.Route,
    covered :: Bool
  }

type Observe = forall a. String -> IO a -> IO (Maybe a)

resource :: WireGuardMTU -> String
resource t = t.namespace.label ++ "/" ++ t.interface.device ++ "/mtu"

-- What an interface needs. Without a snapshot there is nothing to do: the
-- interface is absent or a new selection affects none of its peers.
-- Also counts the interfaces read.
snapshot :: Observe -> Maybe Published -> Namespace -> Devices -> [(WireGuardMTU, WG.Peer -> Bool)] -> IO (Int, [(WireGuardMTU, Maybe Snapshot)])
snapshot observe published ns devices targets = do
  let interface (t, affected) = case M.lookup t.interface devices of
        Just d | d.kind == "wireguard", d.up || not (M.null retiring && null prefixes) -> Right (t, affected, d)
        _ -> Left (t, Nothing)
      (absent, interfaces) = partitionEithers (map interface targets)
  if null interfaces
    then pure (0, absent)
    else NL.inNamespace ns.path $ do
      inode <- fileID <$> getFileStatus "/proc/thread-self/ns/net"
      found <- fmap catMaybes . forM interfaces $ \(t, affected, d) -> observe (resource t) $ do
        -- Peer updates can interrupt a multipart dump. Retry once on a fresh socket.
        let fetch = WG.readPeers t.interface.device
        peers <- catchIOError fetch (const fetch)
        pure (t, d, if not d.up || any affected peers then Just peers else Nothing)
      -- A new selection often leaves every peer here alone.
      (routes, limits) <- if any (\(_, d, peers) -> d.up && isJust peers) found then readRoutes else pure ([], M.empty)
      pure (length found, absent ++ [build entry inode routes limits | entry <- found])
  where
    retiring = maybe M.empty (.retiring) published
    prefixes = maybe [] (.prefixes) published
    active = maybe M.empty (.selections) published
    -- Use the new address for path and MTU lookups before moving the
    -- endpoint. The selected path may itself be IPv4 or use a relay.
    current p
      | null prefixes = p
      | otherwise = p {WG.endpoint = fmap (\e -> e {WG.remote = rebase prefixes e.remote}) p.endpoint}
    build (t, d, found) inode routes limits = (t,) $ do
      peers <- found
      let base = baseRoute d.index routes
          fixed = keepDeviceMTU limits d t
          addresses = M.fromList [(ip, shifted) | p <- peers, let shifted = current p, ip <- p.destinations]
          bases = M.mapMaybeWithKey (\ip _ -> base ip) addresses
          covered = all (.hostsOnly) peers && M.size bases == M.size addresses
          destination old =
            let ip = rebase prefixes old
                paths = if d.up || ip /= old then active else retiring
             in maybe ip (.selected) (M.lookup ip paths)
          moves = M.fromList [(p.key, (p, ip)) | p <- peers, Just e <- [p.endpoint], let ip = destination e.remote, ip /= e.remote]
      if d.up
        then pure (Snapshot t inode d fixed (M.fromList (mapMaybe (owned d.index) routes)) addresses moves bases covered)
        -- A down interface retains endpoints. Release retiring aliases
        -- before acknowledgement, without managing its MTU or routes.
        else Snapshot t inode d True M.empty M.empty moves M.empty False <$ guard (not (M.null moves))

-- Peers that stay at their stable address while the path behind it becomes a
-- direct one, or leads to another physical address. A firewall on that path
-- can wait for a packet from its own side, which a quiet peer would not send.
openings :: Selections -> Selections -> Snapshot -> Map B.ByteString (WG.Peer, IP)
openings old new local =
  M.fromList
    [ (p.key, (p, e.remote))
    | p <- M.elems local.peers,
      Just e <- [p.endpoint],
      Just before <- [M.lookup e.remote old],
      Just now <- [M.lookup e.remote new],
      now.selected == e.remote,
      isNothing now.port,
      (now.physical, now.port) /= (before.physical, before.port)
    ]

-- The two ends change their paths at different times, and the publisher can
-- still be preparing the kernel for this one. Repeat the first packet a few
-- times, to the peers that are still at the same address.
sendAgain :: FilePath -> String -> Map B.ByteString IP -> IO ()
sendAgain path device peers = void . async . trySync . replicateM_ 3 $ do
  threadDelay 3000000
  NL.inNamespace path $ do
    current <- WG.readPeers device
    WG.switchEndpoints device [(p, e.remote) | p <- current, Just e <- [p.endpoint], M.lookup p.key peers == Just e.remote]

type Routes = Map WG.Endpoint WG.Transport

transports :: Namespace -> Devices -> S.Set WG.Endpoint -> IO Routes
transports _ devices _ | M.null devices = pure M.empty
transports ns devices endpoints = NL.inNamespace ns.path $ NL.withRouteLookups $ \request -> do
  let byIndex = M.fromList [(d.index, d) | d <- M.elems devices]
  fmap (M.fromList . catMaybes) . forM (S.toList endpoints) $ \e -> do
    found <- trySync (WG.lookupTransport request byIndex e)
    pure ((e,) <$> either (const Nothing) id found)

selection :: Selections -> WG.Peer -> Maybe Selection
selection selections peer = peer.endpoint >>= \e -> M.lookup e.remote selections

-- The addresses and ports that the packets have on the uplink. A shared path
-- sends them from a socket of its own.
wire :: Selections -> WG.Endpoint -> WG.Endpoint
wire selections e = case M.lookup e.remote selections of
  Nothing -> e
  Just s
    | s.overhead > 0 -> direct {WG.localPort = 0, WG.mark = 0}
    | otherwise -> direct
    where
      direct = e {WG.remote = s.physical, WG.scope = 0, WG.port = fromMaybe e.port s.port}

-- The largest packet inside the tunnel for a packet of this size outside.
innerMTU :: IP -> Family -> Int -> Int -> Int
innerMTU dst outerFamily extra outer = fromInteger (Proof.tunnelMTU (toInteger (headers + extra)) (toInteger (Probe.minimumMTU dst)) (toInteger outer))
  where
    headers = if outerFamily == V4 then 60 else 80

-- Without evidence from the uplink, take the usual size to fit a direct path
-- and only make room for the headers that a shared path adds.
framed :: WireGuardMTU -> IP -> Int -> Selection -> Maybe Int
framed target dst usual s = do
  guard (s.overhead > 0)
  let limit = innerMTU dst (family s.physical) s.overhead (min target.maxPathMTU s.maxPathMTU)
  pure (min usual (max (Probe.minimumMTU dst) (min limit (usual - s.overhead))))

pathFor :: Snapshot -> Selections -> Routes -> IP -> WG.Peer -> NL.Route -> Maybe Path
pathFor local selections routes dst peer base = do
  endpoint <- wire selections <$> peer.endpoint
  route <- M.lookup endpoint routes
  let published = selection selections peer
      extra = maybe 0 (.overhead) published
      -- A published limit grows and shrinks like that of the uplink.
      transport = route {WG.mtu = maybe route.mtu (min route.mtu . (.maxPathMTU)) published}
      outer = min local.target.maxPathMTU transport.mtu
      minimumSize = Probe.minimumMTU dst
      available = innerMTU dst (family endpoint.remote) extra outer
      -- A router can fragment outer IPv4 silently. A successful echo
      -- through that router is no evidence for raising the usual MTU.
      routedV4 = family endpoint.remote == V4 && not transport.onLink
      bound = case local.target.fallbackMTU of
        Nothing -> min available local.device.mtu
        Just fallback | routedV4 || not local.covered -> min available fallback
        Just _ -> available
      deviceBound = if local.fixedMTU then min bound local.device.mtu else bound
      upper = maybe deviceBound (min deviceBound) base.mtu
  guard (upper >= minimumSize)
  pure (Path local.namespaceID local.device.index peer.key endpoint extra transport base.preferredSource upper)

-- Carry learned limits across a device recreation, rebind or route flap.
-- An old *kernel* ceiling must not pin a path after the uplink grows.
seed :: Path -> Int -> Word64 -> Maybe Sample -> Maybe Override -> Sample
seed path fallback received old previous = case old of
  Just s | path == s.path -> s
  Just s
    | path.key == s.path.key,
      isJust s.cap || (path.endpoint == s.path.endpoint && path.overhead == s.path.overhead && path.transport == s.path.transport && path.source == s.path.source) ->
        fresh (s.cap <|> belowCeiling s.path.upper)
  Nothing | Just route <- previous -> fresh (belowCeiling route.mtu)
  _ -> fresh (belowCeiling fallback)
  where
    belowCeiling size = if size < path.upper then Just size else Nothing
    -- Counters survive daemon restarts and endpoint changes. Old traffic
    -- cannot show that a peer is still online. Probing a temporary
    -- endpoint first could also roam the far end onto a one-way path.
    fresh cap =
      let initial = Sample path cap Nothing (Just received) False 0 0 Untried False
       in case old of
            Just s
              | s.path.key == path.key ->
                  let moved = s.path.endpoint /= path.endpoint
                      awaiting = if moved then initial.awaitingRx else s.awaitingRx
                      updated = initial {awaitingRx = awaiting, reply = s.reply}
                   in if not moved && s.reply == Unanswered && not s.probing
                        -- Keep a silent peer's cooldown through local route changes.
                        then updated {active = True, due = s.due, interval = s.interval}
                        else updated
            _ -> initial

plan :: Tracker -> Double -> Namespace -> Snapshot -> Selections -> Routes -> STM (Int, Map IP Override)
plan tracker now ns local selections routes = do
  table <- readTVar tracker.samples
  pending <- newTVar M.empty
  let target = local.target
      prior = M.findWithDefault M.empty target table
      paths = M.mapMaybeWithKey (\dst base -> pathFor local selections routes dst (local.peers M.! dst) base) local.bases
      fallback = fromMaybe local.device.mtu target.fallbackMTU
      -- IP_PMTUDISC_PROBE can bypass a route MTU, but the kernel still
      -- checks the device MTU. Reserve enough room for the largest peer.
      linkMTU
        | local.fixedMTU = local.device.mtu
        | otherwise = maximum (fallback : map (.upper) (M.elems paths))
      consider dst peer = do
        let previous = M.lookup dst local.previous
            seen = M.lookup dst prior
        case (M.lookup dst local.bases, M.lookup dst paths) of
          (Nothing, _) -> pure (seen, Nothing)
          -- An unavailable uplink says nothing about the usable size.
          (Just base, Nothing) -> do
            let safe = if linkMTU > fallback && base.mtu == Nothing then Just (Override base.preferredSource fallback) else Nothing
                usual = fromMaybe fallback base.mtu
                room size = Override base.preferredSource (maybe size (min size . (.mtu)) previous)
            pure (seen, (room <$> (selection selections peer >>= framed target dst usual)) <|> previous <|> safe)
          (Just base, Just path) -> do
            let initial = seed path fallback peer.received seen previous
                size = effectiveMTU initial
                -- Exclude our own echoes and idle WireGuard keepalives.
                traffic = initial.active || maybe False (\lastSent -> peer.sent > lastSent + fromIntegral path.upper + 512) initial.sent
                ready = linkMTU == local.device.mtu && previous == wanted
                due =
                  ready
                    && not initial.probing
                    && now >= initial.due
                    && peer.received > 0
                    && initial.awaitingRx /= Just peer.received
                    && (initial.due == 0 || traffic || size < path.upper)
                next
                  | due = initial {probing = True, due = now, awaitingRx = Nothing, active = False}
                  | otherwise = initial {sent = Just peer.sent, active = traffic}
                defaultMTU = fromMaybe linkMTU base.mtu
                wanted = if size == defaultMTU then Nothing else Just (Override base.preferredSource size)
            when due $ modifyTVar' pending (M.insertWith (++) initial.reply [dst])
            pure (Just next, wanted)
  planned <- M.traverseWithKey consider local.peers
  jobs <- concat . M.elems <$> readTVar pending
  unless (null jobs) $ do
    batch <- Batch target ns.path local.namespaceID now <$> newTVar jobs
    forM_ (take probeWorkers jobs) $ \_ -> writeTQueue tracker.queue batch
    modifyTVar' tracker.counts (\s -> s {pending = s.pending + length jobs})
  writeTVar tracker.samples (M.insert target (M.mapMaybe fst planned) table)
  pure (linkMTU, M.mapMaybe snd planned)

-- The device keeps its usual MTU, and only routes that lead over a shared
-- path get a smaller one.
framing :: Snapshot -> Selections -> (Int, Map IP Override)
framing local selections = (linkMTU, M.mapMaybeWithKey limit local.bases)
  where
    -- Per-peer adjustment can have raised it before it was disabled.
    linkMTU
      | local.fixedMTU = local.device.mtu
      | otherwise = maybe local.device.mtu (min local.device.mtu) local.target.fallbackMTU
    limit dst base = do
      let usual = fromMaybe linkMTU base.mtu
      size <- selection selections (local.peers M.! dst) >>= framed local.target dst usual
      guard (size < usual)
      pure (Override base.preferredSource size)

-- The routes to moving peers that must shrink before the move. What grows
-- waits until after it, since the previous path may not carry more.
beforeMove :: Snapshot -> Int -> Map IP Override -> Map IP Override
beforeMove local linkMTU wanted = M.union (M.mapMaybeWithKey shrink local.bases) local.previous
  where
    size device dst base = maybe (fromMaybe device base.mtu) (.mtu) . M.lookup dst
    shrink dst base = do
      guard (M.member (local.peers M.! dst).key local.moves)
      let next = size linkMTU dst base wanted
      guard (next < size local.device.mtu dst base local.previous)
      pure (Override base.preferredSource next)

apply :: Namespace -> DeviceInfo -> Int -> Map IP Override -> Map IP Override -> IO Int
apply ns device linkMTU previous wanted = do
  let adjust = ["link", "set", "dev", device.nic.device, "mtu", show linkMTU]
  when (device.mtu > linkMTU) (K.ip ns adjust)
  fmap sum . forM [V4, V6] $ \af -> do
    let render op dst args =
          unwords $ ["route", op, show dst, "dev", device.nic.device, "proto", show protocolTag, "metric", "1"] ++ args
        remove = [render "del" dst [] | dst <- M.keys (M.difference previous wanted), family dst == af]
        -- Linux lifts IPv6 route MTUs equal to the old link MTU during
        -- a raise. Apply those immediately after it in the same batch.
        raise = af == V6 && device.mtu < linkMTU
        change =
          [ ( after,
              render
                (if M.member dst previous then "change" else "add")
                dst
                (maybe [] (\src -> ["src", show src]) route.source ++ ["mtu", show route.mtu])
            )
          | (dst, route) <- M.toList wanted,
            family dst == af,
            let after = raise && route.mtu == device.mtu,
            after || M.lookup dst previous /= Just route
          ]
        (late, early) = partition fst change
        commands = remove ++ map snd early ++ [unwords adjust | raise] ++ map snd late
    unless (null commands) $ void (feed ns ["ip", familyFlag af, "-batch", "-"] (unlines commands))
    pure (length remove + length change)

-- Whether every interface follows the current selections. Without any, leave
-- interfaces alone that only follow them.
reconcile :: Tracker -> Observe -> Config -> Maybe Published -> (Name -> Bool) -> Map Name Devices -> IO Bool
reconcile tracker observe cfg published touched available = do
  before <- readIORef tracker.followed
  let selections = maybe M.empty (.selections) published
      prefixes = maybe [] (.prefixes) published
      managed = S.fromList [t | t <- cfg.wireguardMTU, t.adaptive || isJust published]
      known = M.restrictKeys before managed
      targets =
        [ (t, affected)
        | t <- S.toList managed,
          let old = M.lookup t known
              changed = maybe M.empty (`difference` selections) old,
          let inventory = isNothing old || touched t.namespace || (t.adaptive && touched t.transportNamespace)
              moved ip = M.member ip changed || (not (null prefixes) && rebase prefixes ip /= ip)
              affected peer = inventory || maybe False (moved . (.remote)) peer.endpoint,
          inventory || not (M.null changed && null prefixes)
        ]
      groups = M.fromListWith (++) [(t.namespace, [entry]) | entry@(t, _) <- targets]
      space name = cfg.namespaces M.! name
      perNamespace names f = fmap (M.fromList . catMaybes) . pooledForConcurrentlyN 8 names $ \name ->
        observe (name.label ++ "/mtu") ((name,) <$> f name)
  -- An interface that fails below does not follow the selections, and the
  -- next pass takes it up again.
  writeIORef tracker.followed (M.withoutKeys known (S.fromList (map fst targets)))
  atomically (modifyTVar' tracker.samples (\m -> M.restrictKeys m (S.filter (.adaptive) managed)))
  when (null cfg.wireguardMTU) (writeIORef tracker.transportsByNamespace M.empty)
  unless (null targets) $ do
    -- A workload route edit need not query every endpoint on an untouched
    -- uplink. A transport notification or full scan discards its entire cache.
    previous <- M.filterWithKey (\name _ -> not (touched name)) <$> readIORef tracker.transportsByNamespace
    let withDevices names action = perNamespace names $ \name -> do
          devices <- case M.lookup name available of
            Just ds -> pure ds
            Nothing -> do
              present <- NS.available (NS.Pin (space name).path "")
              if present then inspect (space name) else pure M.empty
          action name devices
        follow target = modifyIORef' tracker.followed (M.insert target selections)
    localGroups <- withDevices (M.keys groups) $ \name devices ->
      snapshot observe published (space name) devices (groups M.! name)
    let results = concatMap snd (M.elems localGroups)
        locals = mapMaybe snd results
        endpoints =
          M.fromListWith
            S.union
            [ (name, S.singleton outer)
            | local <- locals,
              local.target.adaptive,
              let name = local.target.transportNamespace
                  cached = M.findWithDefault M.empty name previous,
              peer <- M.elems local.peers,
              Just e <- [peer.endpoint],
              let outer = wire selections e,
              M.notMember outer cached
            ]
    forM_ results $ \(target, local) -> when (isNothing local) (follow target)
    found <- withDevices (M.keys endpoints) $ \name devices ->
      transports (space name) devices (endpoints M.! name)
    let paths = M.unionWith M.union previous found
    writeIORef tracker.transportsByNamespace $! paths
    atomically $ modifyTVar' tracker.counts (\s -> s {devices = s.devices + sum (map fst (M.elems localGroups)), lookups = s.lookups + sum (map S.size (M.elems endpoints))})
    forM_ locals $ \local -> do
      done <- observe (resource local.target) $ do
        let ns = space local.target.namespace
            routes = M.findWithDefault M.empty local.target.transportNamespace paths
            count amount add = when (amount > 0) $ atomically $ modifyTVar' tracker.counts (add amount)
            adjust linkMTU old new = apply ns local.device linkMTU old new >>= \n -> count n (\k s -> s {changes = s.changes + k})
        now <- getMonotonicTime
        (linkMTU, wanted) <- if local.device.up && local.target.adaptive then atomically (plan tracker now ns local selections routes) else pure (framing local selections)
        let interim = if M.null local.moves then local.previous else beforeMove local linkMTU wanted
        adjust local.device.mtu local.previous interim
        let sending = M.union local.moves (openings (M.findWithDefault M.empty local.target known) selections local)
        unless (M.null sending) $ do
          NL.inNamespace ns.path (WG.switchEndpoints local.target.interface.device (M.elems sending))
          count (M.size local.moves) (\k s -> s {switches = s.switches + k})
          when local.device.up (sendAgain ns.path local.target.interface.device (M.map snd sending))
        adjust linkMTU interim wanted
      when (isJust done) (follow local.target)
      -- Only a host route can carry a limit of its own. Traffic to a range
      -- still flows, so do not hold up the acknowledgement.
      let ranges = S.size (S.fromList [p.key | p <- M.elems local.peers, not p.hostsOnly, Just s <- [selection selections p], s.overhead > 0])
      void . observe (resource local.target ++ "/ranges") $
        when (ranges > 0) (fail (show ranges ++ " peers on shared paths have allowed IPs other than /32 and /128, so their packets can be too large"))
  after <- readIORef tracker.followed
  pure (all (`M.member` after) managed)
  where
    -- What differs in either direction, by address.
    difference = M.mergeWithKey (\_ a b -> if a == b then Nothing else Just ()) void void

retire :: Observe -> Maybe Config -> Config -> IO Bool
retire observe current old = do
  let identity t = (t.namespace, t.interface)
      keep = S.fromList (map identity (maybe [] (.wireguardMTU) current))
      removed = filter (\t -> S.notMember (identity t) keep) old.wireguardMTU
  results <- forM removed $ \target -> do
    -- Teardown may remove the device or a route during ip -batch.
    let cleanup = restore target
    observe (resource target ++ "/retire") (catchIOError cleanup (const cleanup))
  pure (all isJust results)
  where
    restore target = do
      let ns = old.namespaces M.! target.namespace
      present <- NS.available (NS.Pin ns.path "")
      when present $ do
        devices <- inspect ns
        forM_ (M.lookup target.interface devices) $ \d -> when (d.kind == "wireguard") $ do
          (routes, limits) <- NL.inNamespace ns.path readRoutes
          let previous = M.fromList (mapMaybe (owned d.index) routes)
              mtu = if not target.adaptive || keepDeviceMTU limits d target then d.mtu else fromMaybe d.mtu target.fallbackMTU
          void (apply ns d mtu previous M.empty)
