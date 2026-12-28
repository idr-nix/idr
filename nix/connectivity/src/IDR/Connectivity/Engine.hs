{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Engine (run) where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, race_)
import Control.Concurrent.STM
import Control.Monad (forM_, forever, guard, unless, void, when)
import Data.Aeson (Value (..), decodeStrict', object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Containers.ListUtils (nubOrd)
import Data.IORef
import Data.IP (IP)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as Text
import GHC.Clock (getMonotonicTime)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (encodeState, readSaved)
import IDR.Connectivity.Check qualified as Check
import IDR.Connectivity.Datagram qualified as Datagram
import IDR.Connectivity.Dht qualified as Dht
import IDR.Connectivity.Diagnostics qualified as D
import IDR.Connectivity.Forward qualified as F
import IDR.Connectivity.Kernel qualified as Kernel
import IDR.Connectivity.Local
import IDR.Connectivity.Paths qualified as P
import IDR.Connectivity.Probe qualified as Probe
import IDR.Connectivity.Server qualified as Server
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import MAlonzo.Code.Choice qualified as Policy
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP)
import System.Random (randomRIO)
import System.Timeout (timeout)

data World = World
  { cfg :: Config,
    keys :: TVar Check.Credentials,
    socket :: Server.Transport,
    dht :: Dht.Discovery,
    history :: D.History,
    forwarder :: F.Forwarder,
    metrics :: T.Telemetry,
    boot :: String,
    started :: Double,
    dirty :: TVar (Maybe Bool),
    lastConflict :: IORef (Maybe (Double, IP))
  }

data Loop = Loop
  { known :: P.Peers,
    net :: LocalNetwork,
    inventory :: Inventory,
    advert :: Maybe Advert,
    applied :: Map Identity Route,
    sources :: Probe.Sources,
    labels :: Map Text [String],
    statuses :: Map Text T.PeerState,
    recent :: [Value],
    lastBroker :: (Maybe Text, String),
    lastRelay :: Maybe Lease,
    channels :: S.Set Contact,
    nextTick :: Double,
    nextRead :: Double,
    nextAudit :: Double,
    refresh :: Double,
    nextSolicit :: Double,
    sleepOffset :: Double,
    uplink :: Maybe (Double, T.Trigger),
    rotation :: Rotation,
    appliedOnce :: Bool,
    renumber :: Map IP Identity,
    awaiting :: Maybe Pending,
    retrying :: Bool
  }

data Rotation = Rotation {revision :: Int, attempts :: Int, nextRotate :: Maybe (Double, Maybe Text)}

-- A handover can still be holding old addresses, or it can be complete
-- except for a final increase of the MTU on a less expensive path.
data Pending = Preparing String | Growing String

preparing :: Maybe Pending -> Bool
preparing (Just Preparing {}) = True
preparing _ = False

checkpoint :: FilePath
checkpoint = "/var/lib/idr-connectivity/routes.json"

reportConflict :: World -> Double -> Maybe IP -> IO ()
reportConflict env now conflict = forM_ conflict $ \ip -> do
  prior <- readIORef env.lastConflict
  when (maybe True (\(at, _) -> now - at >= 60) prior) $
    logLine ("Transport address collision at " ++ show ip ++ ". Kept the existing assignment and refused the new peer.")
  writeIORef env.lastConflict (Just (now, ip))
  T.addressConflict env.metrics

run :: Config -> IO ()
run cfg = T.withTelemetry $ \metrics -> do
  keys <- Check.load cfg
  boot <- takeWhile (/= '\n') <$> readFile "/proc/sys/kernel/random/boot_id"
  let identity = Check.localIdentity keys
      local = P.localPair cfg identity
      -- The first netlink snapshot, like later ones, can be interrupted
      -- by another interface coming up. Take it inside the retry loop.
      net = unknownNetwork cfg
  Kernel.prepare cfg local
  restore <- readSaved 2 checkpoint
  started <- bootTime
  let (peers, renumber, conflict) = case restore of
        Just (prior, saved) | boot == prior -> P.restore cfg identity net started saved
        _ -> (M.empty, M.empty, Nothing)
      initial = Loop peers net emptyInventory Nothing M.empty M.empty M.empty M.empty [] (Nothing, "") Nothing S.empty 0 0 0 0 0 0 Nothing (Rotation 0 0 Nothing) False renumber Nothing False
  Server.withTransport cfg $ \socket -> F.withForwarder cfg.maxPeers socket local metrics $ \f -> do
    dirty <- newTVarIO (Just True)
    credentials <- newTVarIO keys
    history <- D.new
    dht <- Dht.new cfg keys history
    lastConflict <- newIORef Nothing
    let world = World cfg credentials socket dht history f metrics boot started dirty lastConflict
        wake changed = do
          T.notified metrics (if changed then T.RouteChanged else T.PeerChanged)
          atomically $ modifyTVar' dirty (Just . (changed ||) . fromMaybe False)
        watchChanges = forever $ do
          result <- trySync (watch wake)
          either (logLine . describe) pure result
          wake True
          threadDelay 1000000
    reportConflict world started conflict
    T.notified metrics T.Started
    void $
      installHandler
        sigHUP
        ( Catch $ do
            T.notified metrics T.SettingsChanged
            refreshed <- trySync (Check.reload cfg keys)
            case refreshed of
              Left _ -> logLine "Could not reload introduction credentials"
              Right updated -> atomically (writeTVar credentials updated >> Dht.reload dht updated) >> wake True
        )
        Nothing
    race_
      (concurrently_ (Server.serve cfg keys socket metrics history (F.input f)) (Dht.run cfg metrics dht))
      (concurrently_ watchChanges (loop world initial))

loop :: World -> Loop -> IO ()
loop env old = do
  -- Coalesce interface churn and simultaneous replies before a route
  -- transaction. Data sockets, the kernel and the retry timers stay live.
  threadDelay 50000
  void $
    timeout 950000 $
      atomically $
        (readTVar env.dirty >>= check . isJust)
          `orElse` Server.updates env.socket
          `orElse` F.pending env.forwarder
  event <- atomically (swapTVar env.dirty Nothing)
  now <- bootTime
  result <- trySync (step env old now event)
  case result of
    Right new -> loop env new
    Left e -> do
      logLine ("Connectivity reconciliation failed: " ++ describe e)
      unless old.retrying $ do
        T.unsettled env.metrics True
        -- Keep the last observation, but make it clear that it is stale.
        void . trySync $ do
          prior <- File.readOptionalFile (runtime ++ "/status.json")
          let fields = fromMaybe (KM.singleton "version" (Number 1)) (prior >>= decodeStrict')
          output "status.json" (Object (KM.insert "reconciliationFailed" (Bool True) fields))
      threadDelay 1000000
      atomically (writeTVar env.dirty (Just True))
      -- Repeated failures are not repeated resumes from sleep.
      loop env old {nextTick = now, retrying = True}

step :: World -> Loop -> Double -> Maybe Bool -> IO Loop
step env old now event = do
  -- CLOCK_BOOTTIME includes suspend, CLOCK_MONOTONIC does not.
  awake <- getMonotonicTime
  let cfg = env.cfg
      offset = now - awake
      resumed = old.appliedOnce && (offset - old.sleepOffset > 1 || now - old.nextTick > 10)
      scan = resumed || event == Just True || now >= old.nextRead
      inspect = isJust event || scan
      metrics = env.metrics
      success = const T.Succeeded
  (net, inv) <-
    if inspect
      then T.operation metrics T.Reconciliation [T.Cause (if event == Just True then T.LinkChanged else T.Timer)] success $ \span' -> do
        n <- if scan then localNetwork cfg else pure old.net
        found <- T.stage span' T.Discover success (\_ -> inventory cfg n old.inventory)
        pure (n, found)
      else pure (old.net, old.inventory)
  let change
        | not old.appliedOnce = Nothing
        | resumed = Just T.Resumed
        | net.assigned /= old.net.assigned = Just T.AddressChanged
        | net.carriers /= old.net.carriers = Just T.LinkChanged
        | net.gateways /= old.net.gateways = Just T.GatewayChanged
        | otherwise = Nothing
      uplink = ((now,) <$> change) <|> old.uplink
  when scan (Server.localAddresses env.socket (map fst net.assigned))
  forM_ change $ \reason -> do
    T.notified metrics reason
    Server.networkChanged env.socket
    atomically (Dht.networkChanged env.dht)
  (mappings, relay, channels, broker) <- atomically (Server.state env.socket)
  when (broker /= old.lastBroker && not (null cfg.nats)) $
    T.rendezvous metrics (snd broker == "connected")
  keys <- readTVarIO env.keys
  let here = Check.localIdentity keys
      mapped = concatMap (.primary) (M.elems mappings)
      offered = nubOrd (inv.candidates ++ mapped)
      useful candidate = candidate.kind /= Mapped || Candidate Local candidate.destination `notElem` offered
      extra = [c | m <- M.elems mappings, Just (_, c, _) <- [m.alternative], c `notElem` offered, useful c]
      required = filter useful offered ++ [Candidate Relayed r.allocated | Just r <- [relay]]
      local = Advert here (take candidateLimit (required ++ extra)) (relay >>= (.budget)) (fmap (.identifier) relay)
      switched = old.lastRelay /= fmap (.lease) relay
      movement = switched || isJust change || old.advert /= Just local || inv.hosts /= old.inventory.hosts
      retired = if scan then S.fromList (map fst old.net.assigned) S.\\ S.fromList (map fst net.assigned) else S.empty
      round' = Probe.Round cfg keys net inv local env.socket (snd broker == "connected") metrics relay channels now uplink old.sources retired
      (claimed, inventoryConflict) = if inspect then P.claims cfg here inv now old.known else (old.known, Nothing)
      known = if isJust change then M.map (P.moved now relay old.net net) claimed else claimed
      candidates = if switched && isJust relay then M.map (P.reallocated now) known else known
  when (old.advert /= Just local) (output "advert.json" local)
  batch <- atomically (F.takeChecks env.forwarder)
  T.dequeued metrics (length batch)
  let consume = Probe.consume round' candidates batch
  (heard, changedPeer, proofConflict) <-
    if movement && not (null batch)
      then T.operation metrics T.Recheck [T.Cause T.AddressChanged] success $ \span' ->
        T.stage span' T.Authenticate success (const consume)
      else consume
  reportConflict env now (inventoryConflict <|> proofConflict)
  -- A heartbeat for one settled peer need not rebuild the routes, port
  -- sets and telemetry for every other peer. Run timers at least once
  -- per second even while the check queue remains busy.
  if now < old.nextTick && not (changedPeer || inspect || movement) && channels == old.channels
    then pure (old {known = heard})
    else sweep env old {sleepOffset = offset, nextRead = if scan then now + 30 else old.nextRead} round' heard inspect movement broker mappings

sweep :: World -> Loop -> Probe.Round -> P.Peers -> Bool -> Bool -> (Maybe Text, String) -> Map Bool Server.Mapping -> IO Loop
sweep env old round' heard inspect movement broker stun = do
  let cfg = env.cfg
      metrics = env.metrics
      local = round'.local
      now = round'.now
      net = round'.net
      inv = round'.inventory
      relay = round'.relay
      channels = round'.channels
  let audit = old.retrying || now >= old.nextAudit
      refresh = old.retrying || now >= old.refresh
      success = const T.Succeeded
  active <-
    if audit && old.appliedOnce
      then T.operation metrics T.Recheck [T.Cause T.Timer, T.Affected (M.size old.applied)] success $ \work -> do
        (activity, damaged) <- T.stage work T.ConfirmTraffic success (const (traffic env old))
        when (refresh || damaged) $ T.stage work T.UpdateFirewall success $ \_ -> do
          let pair = P.localPair cfg local.identity
          repairs <- Kernel.audit metrics cfg pair (Kernel.translations old.net (M.elems old.applied))
          unless (null repairs) (logLine ("Restored machine connectivity " ++ show repairs))
        pure activity
      else pure M.empty
  let gained = channels S.\\ old.channels
      health key peer =
        let opened = not (S.null gained) && any (\c -> c.kind == Relayed && S.member c.destination gained) (P.candidates inv peer)
            fresh = if opened then peer {P.next = now} else peer
         in P.update net now relay $ case M.lookup key active of
              Nothing -> if audit then P.activity net now relay quiet fresh else fresh
              Just report -> P.activity net now relay report fresh
      updated = M.mapWithKey health heard
      solicit = now >= old.nextSolicit || broker /= old.lastBroker
      revised =
        if inspect
          then M.keysSet (M.differenceWith (\a b -> if a == b then Nothing else Just a) inv.services old.inventory.services)
          else S.empty
      connected =
        M.fromListWith
          S.union
          [ (name, S.singleton ident)
          | (ident, peer) <- M.toList updated,
            not (M.null peer.groups),
            P.ready now relay peer || maybe False (\at -> now - at < 25) peer.lastExchange,
            name <- M.keys peer.groups
          ]
  discovery <- atomically (Dht.reconcile env.dht now local (map fst net.assigned) connected)
  let checkPaths = Probe.checkAll round' movement revised solicit discovery.probes updated
  probed <-
    if movement || not (S.null revised) || not (S.null gained)
      then T.operation
        metrics
        T.Recheck
        [ T.Cause (case round'.uplink of Just (at, why) | at == now -> why; _ | movement -> T.AddressChanged; _ -> T.PeerChanged),
          T.Affected (if movement then M.size updated else S.size revised)
        ]
        success
        $ \span' ->
          T.stage span' T.CheckPeer success (const checkPaths)
      else checkPaths
  acknowledged <- case old.awaiting of
    Nothing -> pure False
    Just (Preparing stamp) -> Kernel.acknowledged stamp
    Just (Growing stamp) -> Kernel.acknowledged stamp
  let proposed = M.mapMaybe (P.route cfg inv relay now) probed
      visible = M.intersection (P.named probed) cfg.peers
      targets = M.mapMaybe (\p -> (\r -> [show (selected r)]) <$> M.lookup p.advert.identity routes) visible
      retired = round'.retired
      -- The IPv4 alias can be reused, or its whole prefix released while
      -- this machine is away. Move any remaining WireGuard endpoint to
      -- the identity-derived IPv6 alias before forgetting the assignment.
      forgotten
        | inspect = M.fromList [(p.addresses.ipv4, key) | (key, p) <- M.toList (M.difference old.known probed)]
        | otherwise = M.empty
      -- An interface can still point at a retired IPv4 alias. Hold its
      -- new owner back from both forwarding and publication until the
      -- network manager has moved that interface, including a down one.
      -- If its original owner returns, there is nothing to move.
      retiring ip owner = fmap (\p -> p.addresses.ipv4) (M.lookup owner probed) /= Just ip
      renumber = M.filterWithKey retiring (M.union old.renumber forgotten)
      routes = if M.null renumber then proposed else M.filter (\r -> M.notMember r.aliases.ipv4 renumber) proposed
      -- A failed handover can leave a different generation on disk
      -- even if the next observation matches the last successful one.
      changed = old.retrying || (acknowledged && preparing old.awaiting) || not old.appliedOnce || old.applied /= routes || old.labels /= targets || not (S.null retired) || old.renumber /= renumber || not (M.null forgotten)
  rotation <- requestRelay env round' old probed discovery
  awaiting <-
    if not changed
      then pure (if acknowledged then Nothing else old.awaiting)
      else do
        pending <- apply env net old {renumber = renumber} routes retired
        output "peers.json" (object ["version" .= (1 :: Int), "peers" .= targets])
        -- Until an alias moves, the old checkpoint is still needed to
        -- reconstruct its owner if the controller itself restarts.
        unless (preparing pending && not (M.null renumber)) $ do
          out <- File.privateFile checkpoint
          File.write File.Atomic (Just 0o600) out (encodeState 2 (env.boot, P.records probed))
        pure pending
  when (old.retrying || isJust old.awaiting /= isJust awaiting) (T.unsettled metrics (isJust awaiting))
  let peerStatus p = case M.lookup p.advert.identity routes of
        Just r | P.ready now relay p -> T.Connected (F.telemetry net r.path r.physical.address)
        _
          | not (P.requested inv p) -> T.Idle
          | now - p.started < 15 -> T.Connecting
          | otherwise -> T.Unavailable
      -- A configured peer outlives the introduction that gave us its
      -- public key. Use one stable name even across a long outage.
      names = M.fromListWith min [(p.advert.identity, label) | (label, p) <- M.toList visible]
      name k = M.findWithDefault (identityText k) k names
      states =
        M.fromList $
          [(name k, peerStatus p) | (k, p) <- M.toList probed]
            ++ [(label, if now - env.started < 15 then T.Connecting else T.Unavailable) | label <- M.keys (M.difference cfg.peers visible)]
      changes = M.differenceWith (\a b -> if a == b then Nothing else Just a) states old.statuses
      recent =
        if M.null changes
          then old.recent
          else
            let endpoints = if M.null names then M.mapKeysMonotonic identityText routes else M.mapKeys name routes
                transition k v =
                  object
                    [ "atBootSeconds" .= (floor now :: Integer),
                      "endpoint" .= (show . selected <$> M.lookup k endpoints),
                      "from" .= (T.stateName <$> M.lookup k old.statuses),
                      "to" .= T.stateName v
                    ]
             in take 16 (map (uncurry transition) (M.toList changes) ++ old.recent)
  forM_ (M.keys (M.difference old.statuses states)) $ \k -> T.setPeer metrics k Nothing
  forM_ (M.toList changes) $
    \(k, v) -> T.setPeer metrics k (Just v)
  wait <- if solicit then randomRIO (if now - env.started < 60 then (4, 6) else (20, 30)) else pure 0
  let nextSolicit = if solicit then now + wait else old.nextSolicit
  when (audit || changed || movement || acknowledged || old.retrying || states /= old.statuses || broker /= old.lastBroker) $ do
    stats <- F.measure env.forwarder now
    conflict <- readIORef env.lastConflict
    observations <- D.snapshot env.history
    let mode r = case r.path of
          Direct c -> if onLink net c.address then "lan" else "direct"
          Punched _ -> "punched"
          Relay {} -> "relay"
        entry k r =
          object
            [ "endpoint" .= show (selected r),
              "transport" .= (mode r :: Text),
              "overhead" .= r.overhead,
              "available" .= maybe False (P.ready now relay) (M.lookup k probed)
            ]
        missing = M.keys (M.difference cfg.peers visible)
        details =
          [D.note "Paths" (Text.pack (show (length [() | T.Connected {} <- M.elems states])) <> " verified")]
            ++ [D.note "Network" "waiting for the network manager" | isJust awaiting]
            ++ [D.Entry "Network" (Text.pack (show why)) (Just at) Nothing | Just (at, why) <- [round'.uplink]]
            ++ D.order cfg
            ++ [D.note "NATS" (maybe "reconnecting" ("connected to " <>) (fst broker)) | not (null cfg.nats)]
            ++ [D.note "TURN" (maybe "no allocation" (\s -> "using " <> s.name <> " over " <> Text.pack (show s.mode)) relay) | not (null cfg.turn)]
            ++ [D.Entry "TURN retry" (maybe "peer check pending" ("peer advertises " <>) next) Nothing (Just at) | Just (at, next) <- [rotation.nextRotate]]
            ++ discovery.diagnostics
            ++ observations
            ++ [D.Entry ("Peer " <> k) "no authenticated introduction" Nothing (Just nextSolicit) | k <- missing]
            ++ concat [P.diagnostics now relay (name k) p | (k, p) <- M.toList probed, P.requested inv p]
    output
      "status.json"
      ( object
          [ "version" .= (1 :: Int),
            "networkPending" .= isJust awaiting,
            "reconciliationFailed" .= False,
            "paths" .= map (uncurry entry) (M.toList routes),
            "recent" .= recent,
            "lastAddressConflict" .= fmap (\(at, ip) -> object ["atBootSeconds" .= (floor at :: Integer), "address" .= show ip]) conflict,
            "rendezvous" .= snd broker,
            "natsServer" .= fst broker,
            "dht" .= discovery.status,
            "diagnostics" .= details,
            "stunServers" .= object ["ipv4" .= fmap (.server) (M.lookup False stun), "ipv6" .= fmap (.server) (M.lookup True stun)],
            "turnServer" .= fmap (.name) relay,
            "relay" .= (show . (.mode) <$> relay),
            "unavailable" .= length (filter (== T.Unavailable) (M.elems states)),
            "queued" .= stats.queued,
            "queueSeconds" .= stats.oldestSeconds,
            "dropped" .= stats.dropped
          ]
      )
  pure
    ( Loop
        probed
        net
        inv
        (Just local)
        routes
        (if changed then Probe.sourcesOf routes else old.sources)
        targets
        states
        recent
        broker
        (fmap (.lease) relay)
        channels
        (now + 1)
        old.nextRead
        (if audit then now + 5 else old.nextAudit)
        (if refresh && audit then now + 120 else old.refresh)
        nextSolicit
        old.sleepOffset
        round'.uplink
        rotation
        True
        (if preparing awaiting then renumber else M.empty)
        awaiting
        False
    )

-- The control socket can still answer while the provider drops traffic
-- to individual service ports. Look for genuinely unanswered traffic;
-- an empty inventory or an idle path is never evidence of a failure.
traffic :: World -> Loop -> IO (Map Identity Activity, Bool)
traffic env old = do
  observed <- F.takeActivity env.forwarder
  -- The shared port itself works if any data service replies. Setup
  -- traffic only proves its own exchange, even on that same socket.
  let evidence (Activity sent replies) r
        | replies `S.isSubsetOf` r.setupPorts, let pending = sent S.\\ replies, not (S.null pending) = Activity pending S.empty
        | otherwise = Activity S.empty replies
      shared = M.intersectionWith evidence observed old.applied
      direct = M.fromList [(selected r, r) | r <- M.elems old.applied, Direct _ <- [r.path]]
  if M.null direct
    then pure (shared, False)
    else do
      result <- trySync (Kernel.unanswered env.metrics direct)
      case result of
        Left e -> do
          logLine ("Cannot inspect traffic: " ++ describe e)
          pure (shared, True)
        Right pending -> pure (M.union shared pending, False)

requestRelay :: World -> Probe.Round -> Loop -> P.Peers -> Dht.Report -> IO Rotation
requestRelay env r old peers discovery = do
  let pending = discovery.waiting
      via p = case p.current of Just (Relay lease _) -> Just lease; _ -> Nothing
      using = isJust . via
      held = fmap (.lease) r.relay
      retrying = filter (\p -> (using p && P.ready r.now r.relay p) || (P.requested r.inventory p && (using p || isJust p.lost))) (M.elems peers)
      targets = filter (\p -> using p || maybe False (\since -> r.now - since >= 5) p.lost) retrying
      servers = length env.cfg.turn
      active = any (\p -> using p && P.ready r.now r.relay p) targets
      secure = any (any (\case Relay {} -> True; _ -> False) . M.keys . (.quarantine)) targets
      need = servers > 0 && not (null targets && null pending)
      contacts = map (P.candidates r.inventory) targets ++ map (.candidates) pending
      remotes = S.fromList [c.destination | cs <- contacts, c <- cs, c.kind == Relayed, addressOK r.net c.destination.address]
      -- Losing a peer is not evidence that the local lease has failed.
      -- Try the other carriers only when the peer still answers elsewhere,
      -- and keep a working lease if it serves even one other machine.
      -- The mesh may itself need this path to publish a new lease.
      -- Prefer a recent round trip to its possibly older snapshot.
      introductions p
        | Just at <- p.lastExchange, r.now - at < 25 = [p.advert]
        | otherwise = [s.transport | s <- take 1 (filter (.present) (M.findWithDefault [] p.advert.identity r.inventory.services))]
      relaying = filter (any ((== Relayed) . (.kind)) . (.candidates)) (pending ++ concatMap introductions targets)
      -- Give a different mapping time to work before TURN is due.
      -- A steady relay or a long-absent peer must not keep republishing
      -- transient mappings for every other peer on this machine.
      recent = [ad | p <- retrying, Just since <- [p.lost], tryMapping r.now (max since (maybe since fst r.uplink)), ad <- introductions p]
      stalled = S.fromList [isV6 c.address | ad <- discovery.explore ++ recent, Candidate kind c <- ad.candidates, kind == Mapped || (kind == Local && publicAddress r.net c.address)]
      -- Only a single, unambiguous match in our own configuration may
      -- influence a retry. Older peers and conflicting hints keep the
      -- normal schedule. A hint never supplies an address to dial.
      follow = do
        local <- r.relay
        hint : rest <- traverse (.relayId) relaying
        guard (hint /= local.identifier && all (== hint) rest)
        [match] <- pure [s.name | s <- env.cfg.turn, Check.relayId s == hint]
        pure match
      prior = old.rotation
      checking = not (S.null remotes) && (not (null relaying) || secure)
      -- Peers on different servers must not keep trading places. Give
      -- one end time to try the other's server before the other moves.
      later = servers > 1 && any (\ad -> r.local.identity < ad.identity) (map (.advert) targets ++ pending)
      -- Only a previously proven channel can fail quickly. Its
      -- replacement still needs time to reach the other machine.
      hintGrace = 5
      grace
        | any (\p -> using p && via p == held) targets = 4
        | isJust follow = hintGrace
        | otherwise = 15
      wait = grace * (if later then 2 else 1) * 2 ^ min 3 (pass prior.attempts)
      pass n = div n servers
      elapsed = maybe False (\(due, target) -> target == follow && r.now >= due) prior.nextRotate
      rotation
        | not need || old.net /= r.net = Rotation prior.revision 0 Nothing
        | held == Nothing || old.lastRelay /= held = prior {nextRotate = Nothing}
        | Policy.retryRelay active checking elapsed = Rotation (prior.revision + 1) (prior.attempts + 1) Nothing
        | active = Rotation prior.revision 0 Nothing
        | servers == 1 && prior.attempts >= 2 = prior {nextRotate = Nothing}
        -- A peer briefly withdraws its address while changing carriers.
        -- Give its next address time to answer without restarting the
        -- entire wait each time it moves.
        | not checking = prior {nextRotate = (\(due, target) -> (max (r.now + min grace hintGrace) due, target)) <$> prior.nextRotate}
        | Just (_, target) <- prior.nextRotate, target == follow = prior
        | Just (due, _) <- prior.nextRotate = prior {nextRotate = Just (min (r.now + wait) (max (r.now + hintGrace) due), follow)}
        | otherwise = prior {nextRotate = Just (r.now + wait, follow)}
  when (not (null (drop 1 env.cfg.stun))) (Server.explore env.socket stalled)
  when (rotation.revision /= prior.revision) $ T.recovery env.metrics (if isJust follow then T.RelayMatch else T.RelayRetry)
  Server.requireRelay env.socket (if need then Just (Server.Demand remotes secure rotation.revision (pass rotation.attempts) follow) else Nothing)
  pure rotation

apply :: World -> LocalNetwork -> Loop -> Map Identity Route -> S.Set IP -> IO (Maybe Pending)
apply env net old routes retired = do
  keys <- readTVarIO env.keys
  let target = M.elems routes
      oldRules = Kernel.translations old.net (M.elems old.applied)
      rules = Kernel.translations net target
      local = P.localPair env.cfg (Check.localIdentity keys)
      cost r = r.overhead - r.maxPathMTU + if isV6 r.physical.address then 80 else 60
      before key new = case M.lookup key old.applied of
        Just prior | cost prior > cost new -> prior
        _ -> new
      staged = M.mapWithKey before routes
      success = const T.Succeeded
      arrived = M.differenceWith (\a b -> if a == b then Nothing else Just a) routes old.applied
      changes = M.size arrived + M.size (M.difference old.applied routes)
      details = case M.toList arrived of
        [(key, r)]
          | changes == 1 ->
              [T.To (F.telemetry net r.path r.physical.address), T.Mtu r.maxPathMTU]
                ++ [T.From (F.telemetry old.net p.path p.physical.address) | Just p <- [M.lookup key old.applied]]
        _ -> []
  T.operation env.metrics T.Handover (T.Affected changes : details) success $ \work -> do
    -- When renumbering, stop translating incoming traffic to old aliases
    -- before WireGuard moves. Otherwise a late reply can move it back.
    -- Keep the old route until all registered interfaces have moved.
    (obsolete, prefixes) <- if old.appliedOnce && not (preparing old.awaiting) then pure ([], []) else Kernel.retiring env.cfg local (Check.localIdentity keys)
    let moving = not (M.null old.renumber && null prefixes)
        install = T.stage work T.UpdateFirewall success $
          \_ -> Kernel.install env.metrics env.cfg local (if old.appliedOnce then Just oldRules else Nothing) rules retired obsolete
    when moving install
    -- Normally shrink the MTU before switching. A stalled manager must
    -- not stall all discovery or discard incoming proofs. Leave the
    -- latest request published and poll on subsequent sweeps instead.
    let outcome done = if done then T.Succeeded else T.Failed T.TimedOut
    ready <-
      if env.cfg.network && (staged /= old.applied || moving || preparing old.awaiting)
        then T.stage work T.UpdateMtu outcome $ \mtu -> do
          stamp <- Kernel.advertise env.cfg old.renumber prefixes (M.elems staged)
          let acknowledged = do
                done <- Kernel.acknowledged stamp
                unless done (threadDelay 50000 >> acknowledged)
          T.stage mtu T.WaitBatch outcome $ \_ ->
            if preparing old.awaiting
              then Kernel.acknowledged stamp
              else isJust <$> timeout 4000000 acknowledged
        else pure True
    when (not ready && not (preparing old.awaiting)) (logLine "Network manager has not acknowledged the path update. Keeping old aliases reserved.")
    when (not moving && (not old.appliedOnce || oldRules /= rules || not (S.null retired))) install
    when ready (Kernel.release obsolete)
    T.stage work T.UpdateRoutes success $ \_ -> do
      F.replace env.forwarder net target
      if not ready
        then Just . Preparing <$> Kernel.advertise env.cfg old.renumber prefixes target
        else do
          stamp <- Kernel.advertise env.cfg M.empty [] target
          -- Forward immediately with the old, smaller MTU. Callers
          -- waiting to send at full size need the manager's final ack.
          done <- if env.cfg.network then Kernel.acknowledged stamp else pure True
          pure (if done then Nothing else Just (Growing stamp))
