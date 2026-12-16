{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- Each workload's mesh state for operators and monitoring, read from what the
-- agent and netd keep under /run and from the workload's WireGuard link. It
-- needs root to read netd's state and to enter the workload namespaces.
module IDR.Mesh.Status (printStatus, writeMetrics) where

import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (IOException, try)
import Control.Monad (forM, guard, unless)
import Data.Aeson
import Data.Aeson.Encode.Pretty qualified as Pretty
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe, maybeToList)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Generics (Generic)
import IDR.Common.Readiness qualified as Health
import IDR.Mesh.Addresses (addressesFile, addressesVersion)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common (atomicWriteWithMode, describe, encodeState, listIfPresent, logLine, readOptionalFile, readRegularFile, readSaved, trySync)
import IDR.Mesh.Converge (defaultMaxInstances, snapshotDirectory)
import IDR.Mesh.Device qualified as D
import IDR.Mesh.Etcd.Usage (Usage (..), usageFile, usageVersion)
import IDR.Mesh.Firewall qualified as Firewall
import IDR.Mesh.Instance (registeredDirectory, registeredVersion)
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Netd.Shared qualified as Shared
import IDR.Mesh.PeerData (InstanceId, ServiceId, instanceIdText, serviceIdText)
import IDR.Mesh.Peers (snapshotVersion)
import IDR.Mesh.Probe (Target, unhealthyFile, unhealthyVersion)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Sharing (identityDirectory, proposalsDirectory)
import IDR.Mesh.Singleton qualified as Singleton
import IDR.Mesh.UnitState (ServiceState (..), UnitState (..), serviceStates, unitRunning, unitStates)
import System.Directory (doesFileExist)
import System.FilePath ((<.>), (</>))
import System.IO.Error (isDoesNotExistError)
import UnliftIO.Async (pooledForConcurrentlyN)

data Host = Host
  { publicAddresses :: Maybe [Text],
    unhealthyEndpoints :: [Target],
    workloads :: Map String Workload,
    attachments :: [Attached],
    -- What the agent asked of etcd since it started, by mesh prefix.
    etcdUsage :: Map Text Usage
  }

instance ToJSON Host where
  toJSON h =
    object
      [ "publicAddresses" .= publicAddresses h,
        "unhealthyEndpoints" .= unhealthyEndpoints h,
        "workloads" .= workloads h,
        "attachments" .= attachments h,
        "etcd" .= etcdUsage h
      ]

data Attached = Attached
  { entry :: A.Entry,
    pool :: Maybe Text,
    detailed :: Bool,
    sample :: Maybe Workload
  }
  deriving (Generic)

instance ToJSON Attached where
  toJSON a = object ["entry" .= entry a, "pool" .= pool a, "status" .= sample a, "issues" .= issues a]

data Workload = Workload
  { service :: ServiceId,
    -- netd has its namespace up.
    up :: Bool,
    -- One elected candidate at a time registers and runs.
    singleton :: Bool,
    -- The instance the agent holds a registration for.
    instance' :: Maybe Text,
    discoveredRevision :: Maybe Integer,
    appliedRevision :: Maybe Integer,
    peers :: Peers,
    wireguard :: Maybe WireGuard,
    -- Only while the workload is up; netd keeps its last report after it stops.
    pskMismatches :: Maybe Int,
    -- Discovered peer instances beyond the workload's limit for their service.
    ignoredInstances :: Maybe Int,
    peerCapacity :: Maybe (Map ServiceId Capacity),
    -- Peer services that etcd does not let the agent read.
    deniedServices :: Maybe [ServiceId],
    -- Values of its service whose proposal etcd has not stored yet.
    pendingProposals :: Maybe [Text],
    -- Trusted peer values, as "<service id>/<name>", of which its bundle holds
    -- no certificate.
    missingTrust :: Maybe [Text],
    -- Its unit runs, as systemd tells: not stopped, failed or restarting.
    -- Absent, as `ready` is, while another service's election holds the unit
    -- back on a standby.
    active :: Maybe Bool,
    invocation :: Maybe Text,
    -- Only for a workload that has readiness checks. A missing or expired
    -- report from a required checker makes the workload unready.
    ready :: Maybe Bool,
    checks :: Maybe (Map Text Text),
    roll :: Maybe Roll,
    -- With rolling restarts: whether the running invocation started with the
    -- definition that the system now wants, and serves.
    rollout :: Maybe Rollout,
    -- How often systemd restarted the unit after it exited, as after a crash.
    restarts :: Maybe Int,
    -- Only while the workload is up: its last reload failed, so it runs with
    -- older configuration or values.
    reloadFailed :: Maybe Bool,
    -- Only while the workload is up: its firewall is not that of the
    -- configuration, as when applying a deployment's rules failed.
    firewallOutdated :: Maybe Bool,
    -- Packets from the mesh that its firewall refused since its rules
    -- last changed.
    firewallRefused :: Maybe Int,
    -- By value of its service, the instances, as "<service id>/<instance
    -- id>", that do not rely on the value's first certificate yet.
    holdouts :: Maybe (Map Text [Text]),
    -- Among them, those that rely on none of the value's certificates.
    unlisted :: Maybe (Map Text [Text])
  }
  deriving (Generic)

instance ToJSON Workload where
  toJSON = genericToJSON defaultOptions {fieldLabelModifier = filter (/= '\'')}

-- The latest restart request. Keep its operation and reason in the
-- JSON status and emit only the bounded phase as a metric label.
data Roll = Roll {rollPhase :: Text, rollInvocation :: Text, rollDetail :: Value}

instance FromJSON Roll where
  parseJSON = withObject "mesh restart result" $ \o -> do
    v <- o .: "version" :: Parser Int
    p <- o .: "phase"
    unless (v == 1 && p `elem` ["waiting", "draining", "starting", "ready", "failed"]) $ fail "Unknown mesh restart result"
    Roll p <$> o .: "invocation" <*> pure (Object o)

instance ToJSON Roll where
  toJSON = rollDetail

readRoll :: String -> IO (Maybe Roll)
readRoll name = do
  found <- trySync (readOptionalFile ("/run/idr-mesh-roll" </> name </> "result.json"))
  pure (either (const Nothing) id found >>= decodeStrict')

data Rollout = Rollout {wanted :: Maybe Text, running :: Maybe Text, current :: Bool}

instance ToJSON Rollout where
  toJSON r = object ["desired" .= wanted r, "running" .= running r, "current" .= current r]

-- The definition in the system's rolling profile: Nothing without rolling
-- restarts, Just Nothing when unreadable. A symlink into the system's /etc.
readDesired :: String -> IO (Maybe (Maybe Text))
readDesired name = do
  profile <- try (readRegularFile ("/etc/idr-mesh/rolling" </> name <.> "json"))
  pure $ case profile of
    Left e | isDoesNotExistError (e :: IOException) -> Nothing
    Left _ -> Just Nothing
    Right bytes -> Just (decodeStrict' bytes >>= parseMaybe (withObject "rolling profile" (.: "generation")))

-- The desired definition and the one that the running invocation started
-- with, as its readiness report tells.
rolloutOf :: Maybe Text -> Maybe Bool -> Maybe Text -> Rollout
rolloutOf started ready desired = Rollout desired started (isJust desired && started == desired && ready == Just True)

-- Discovered peer instances, by whether their registration is in etcd.
data Peers = Peers {present :: Int, absent :: Int} deriving (Generic)

instance ToJSON Peers

data Capacity = Capacity {discovered :: Int, limit :: Int, excluded :: Int} deriving (Generic)

instance ToJSON Capacity

data WireGuard = WireGuard {installed :: Int, recentHandshakes :: Int} deriving (Generic)

instance ToJSON WireGuard where
  toJSON w = object ["peers" .= installed w, "recentHandshakes" .= recentHandshakes w]

-- A handshake this recent shows a live session: WireGuard renews it about
-- every two minutes while the link is kept alive.
recentSeconds :: Integer
recentSeconds = 180

collect :: IO Host
collect = do
  inventory <- Inventory.readInventory
  now <- floor <$> getPOSIXTime
  let services = Inventory.services inventory
  -- Read desired definitions before sampling invocations.
  profiles <- Map.traverseWithKey (\name service -> (,) service <$> readDesired name) services
  units <- unitStates (Map.keys services)
  held <- Set.fromList . concat <$> mapM (uncurry (members services)) (Map.toList services)
  counters <- serviceStates (Map.keys services)
  -- Serialize libnftables' process-wide parser while other probes run.
  nft <- newMVar ()
  states <- pooledForConcurrentlyN 8 (Map.mapWithKey (,) profiles) (\(name, profile) -> workload nft now units counters (Set.member name held) name profile)
  keys <- A.listing
  attached <- fmap catMaybes . pooledForConcurrentlyN 8 keys $ \k -> do
    value <- trySync (A.readEntry k)
    either (logLine . describe) (const (pure ())) value
    forM (either (const Nothing) id value) $ \e -> do
      let name = NS.serviceName (A.workload e)
          selected = Map.lookup (A.templateName (A.template e)) (Inventory.templates inventory)
      state' <- forM selected $ \t -> do
        measured <- workload nft now Map.empty counters False name (Inventory.policy t, Nothing)
        pure measured {active = Just (A.phase e == A.Attached), ready = Just (R.eligible (A.health e)), checks = Just (R.checks (A.health e))}
      pure (Attached e (Inventory.pool <$> selected) (any Inventory.detailedMetrics selected) state')
  addresses <- readSaved addressesVersion addressesFile
  unhealthy <- fromMaybe Set.empty <$> readSaved unhealthyVersion unhealthyFile
  used <- fromMaybe Map.empty <$> readSaved usageVersion usageFile
  pure
    Host
      { publicAddresses = addresses >>= parseMaybe (withObject "host addresses" (.: "publicAddresses")),
        unhealthyEndpoints = Set.toList unhealthy,
        workloads = states,
        attachments = attached,
        etcdUsage = used
      }

-- The other workloads that a singleton starts and stops with itself, while
-- this machine is not its owner.
members :: Map String Inventory.Service -> String -> Inventory.Service -> IO [String]
members services owner declared = case (Inventory.singleton declared, NS.parseService owner) of
  (Just election, Right ns) -> do
    elected <- doesFileExist (Singleton.marker ns)
    pure [member | not elected, member <- Inventory.units election, member /= owner, Map.member member services]
  _ -> pure []

workload :: MVar () -> Integer -> Map String UnitState -> Map String ServiceState -> Bool -> String -> (Inventory.Service, Maybe (Maybe Text)) -> IO Workload
workload nft now units counters waits name (declared, rolling) = do
  let unit = Map.lookup name units
      counter = Map.lookup name counters
  status <- readSaved Netd.statusVersion (Netd.statusFile name) :: IO (Maybe Netd.Status)
  registered <- readSaved registeredVersion (registeredDirectory </> name) :: IO (Maybe InstanceId)
  snapshot <- readSaved snapshotVersion (snapshotDirectory </> name <.> "json") :: IO (Maybe Value)
  desired <- readSaved Netd.desiredVersion (Netd.appliedDirectory name </> "desired.json") :: IO (Maybe Value)
  psk <- readSaved Netd.pskStatusVersion (Netd.appliedDirectory name </> "psk.json") :: IO (Maybe [Value])
  proposals <- if null (Inventory.shared declared) then pure Nothing else Just <$> waitingProposals name declared
  trusted <- if all null (Inventory.trust declared) then pure Nothing else Just <$> Shared.trustedFingerprints name declared
  result <- if isJust (A.slot name) then pure Nothing else readRoll name
  health <- case (Inventory.healthChecked declared, unit >>= unitInvocation) of
    (True, Just ident) -> Health.readReadiness name ident
    _ -> pure Nothing
  link <- case (status, NS.parseService name) of
    -- The workload can go down while this reads its link.
    (Just _, Right ns) -> either (const Nothing) Just <$> trySync (map D.handshake . Map.elems . D.peers <$> D.readDevice ns)
    _ -> pure Nothing
  firewall <- case (status, NS.parseService name) of
    (Just _, Right ns) -> either (const Nothing) Just <$> trySync (Firewall.state nft ns)
    _ -> pure Nothing
  let presence = fromMaybe [] (snapshot >>= parseMaybe snapshotPresence)
      -- The applied selection includes extra tunnels for draining peers.
      -- A newer discovery cannot yet tell us which peers netd excluded.
      capacity = do
        before <- snapshot
        after <- desired
        revision' <- parseMaybe revision before
        guard (parseMaybe revision after == Just revision')
        -- Discovery keeps an instance whose registration is gone until it is
        -- retired, also one of a machine that never returns. It counts
        -- neither as discovered nor as excluded, or the alerts on excluded
        -- instances would not clear.
        available <- parseMaybe (slots "serviceId" (.: "registrationPresent")) before
        used <- parseMaybe (slots "service" (const (pure True))) after
        let summarize s ids =
              Capacity
                (Set.size ids)
                (Map.findWithDefault defaultMaxInstances s (Inventory.maxInstances declared))
                (Set.size (Set.difference ids (Map.findWithDefault Set.empty s used)))
        pure (Map.mapWithKey summarize available)
      recent at = at > 0 && now - at < recentSeconds
      withdrawing = case (result, unit >>= unitInvocation) of
        (Just operation, Just ident) -> rollPhase operation `elem` ["draining", "starting"] && rollInvocation operation == ident
        _ -> False
      readiness = Just (not withdrawing && maybe False (\u -> unitRunning u && unitNetworkReady u) unit && (not (Inventory.healthChecked declared) || maybe False Health.ready health))
  -- Also while a replacement waits for its checks, to tell which one that is.
  let started = maybe False (\u -> unitRunning u || unitActive u == "activating") unit
  let progress = rolloutOf (if started then health >>= Health.definition else Nothing) readiness <$> rolling
  pure
    Workload
      { service = Inventory.id declared,
        up = maybe False (const True) status,
        singleton = isJust (Inventory.singleton declared),
        instance' = instanceIdText <$> registered,
        discoveredRevision = snapshot >>= parseMaybe revision,
        appliedRevision = desired >>= parseMaybe revision,
        peers = Peers (length (filter id presence)) (length (filter not presence)),
        wireguard = (\ps -> WireGuard (length ps) (length (filter recent ps))) <$> link,
        pskMismatches = length (mapMaybe (parseMaybe mismatch) (fromMaybe [] psk)) <$ status,
        ignoredInstances = sum . fmap excluded <$> capacity,
        peerCapacity = capacity,
        deniedServices = snapshot >>= parseMaybe snapshotDenied,
        pendingProposals = proposals,
        missingTrust = Map.keys . Map.filter null <$> trusted,
        active = if waits then Nothing else unitRunning <$> unit,
        invocation = unit >>= unitInvocation,
        ready = if waits then Nothing else readiness,
        checks = Health.checks <$> health,
        roll = result,
        rollout = progress,
        restarts = serviceRestarts <$> counter,
        reloadFailed = (/= "success") . serviceReload <$> (counter <* status),
        firewallOutdated = Firewall.outdated <$> firewall,
        firewallRefused = Firewall.refused <$> firewall,
        holdouts = ownValues snapshot "holdouts",
        unlisted = ownValues snapshot "unlisted"
      }
  where
    revision = withObject "mesh state" (.: "revision") :: Value -> Parser Integer
    snapshotPresence = withObject "mesh peer snapshot" $ \o ->
      o .: "peers" >>= traverse (withObject "mesh peer" (.: "registrationPresent"))
    -- The instances by service of the listed peers that `counted` selects.
    slots field counted = withObject "mesh peer list" $ \o -> do
      let slot = withObject "mesh peer" $ \p -> do
            selected <- counted p
            peer <- p .: "instanceId"
            (,) <$> p .: field <*> pure (if selected then Set.singleton peer else Set.empty)
      Map.fromListWith Set.union <$> (o .: "peers" >>= traverse slot) :: Parser (Map ServiceId (Set.Set InstanceId))
    snapshotDenied = withObject "mesh peer snapshot" $ \o ->
      o .:? "unread" .!= [] :: Parser [ServiceId]
    -- By value of the workload's service, from the snapshot.
    ownValues snap field
      | null (Inventory.shared declared) = Nothing
      | otherwise = snap >>= parseMaybe (withObject "mesh peer snapshot" (\o -> o .:? field .!= Map.empty)) :: Maybe (Map Text [Text])
    -- An entry whose installed key is not the agreed one, or that has none.
    mismatch = withObject "mesh PSK status" $ \o -> do
      installedKey <- o .: "installed" :: Parser Value
      agreedKey <- o .:? "agreed" :: Parser (Maybe Value)
      if agreedKey == Just installedKey then fail "agreed" else pure ()

-- The shared values whose proposal waits for the agent or for etcd: root
-- proposes <name>.json, which the agent takes as <name>.taken.
waitingProposals :: String -> Inventory.Service -> IO [Text]
waitingProposals name declared = do
  files <- listIfPresent (proposalsDirectory (identityDirectory name (Inventory.ipv6Prefix declared) (Inventory.id declared)))
  pure [value | value <- Inventory.shared declared, any ((`elem` files) . (T.unpack value <.>)) ["json", "taken"]]

printStatus :: IO ()
printStatus = collect >>= BLC.putStrLn . Pretty.encodePretty' layout
  where
    layout = Pretty.defConfig {Pretty.confIndent = Pretty.Spaces 2, Pretty.confCompare = compare}

-- Resolve each condition on one instance. Combining peer counts first
-- could hide a failed attachment behind a healthy replica.
issues :: Attached -> [Text]
issues a = case sample a of
  Nothing -> ["withdrawal"]
  Just w
    | A.phase e /= A.Attached -> ["setup"]
    | otherwise ->
        concat
          [ ["registration" | not (isJust (instance' w))],
            ["observation" | not (up w && isJust (wireguard w) && isJust (firewallOutdated w) && isJust (discoveredRevision w) && isJust (appliedRevision w))],
            ["convergence" | isJust (discoveredRevision w) && discoveredRevision w /= appliedRevision w],
            ["denied" | any (not . null) (deniedServices w)],
            ["firewall" | firewallOutdated w == Just True],
            ["credentials" | any (> 0) (pskMismatches w)],
            ["trust" | any (not . null) (missingTrust w)],
            ["capacity" | any (> 0) (ignoredInstances w)],
            ["readiness" | R.state (A.health e) `elem` ["unready", "unknown"]]
          ]
  where
    e = entry a

type Since = Map Text (Map Text Int)

attachmentMetrics :: Host -> Int -> Since -> (Since, String)
attachmentMetrics host now previously =
  ( current,
    concat
      [ totals "idr_mesh_attachments" "Attached runtime namespaces." (const True),
        totals "idr_mesh_attachments_ready" "Attachments reporting ready." (R.eligible . A.health . entry),
        totals "idr_mesh_attachments_draining" "Attachments withdrawing from discovery." ((== "draining") . R.state . A.health . entry),
        family "idr_mesh_attachment_issues" "Attachments affected by each condition." (byReason length),
        family "idr_mesh_attachment_oldest_issue_seconds" "Age of the oldest continuing condition on one attachment." (byReason (\times -> now - minimum times))
      ]
  )
  where
    token = A.keyText . A.key . entry
    labels a = [("template", T.pack (A.templateName (A.template (entry a)))), ("pool", fromMaybe "" (pool a)), ("service", serviceIdText (A.service (entry a)))]
    groups = Map.fromListWith (++) [(labels a, [a]) | a <- attachments host]
    started a reason = min now (Map.findWithDefault now reason (Map.findWithDefault Map.empty (token a) previously))
    current = Map.fromList [(token a, Map.fromList [(reason, started a reason) | reason <- reasons]) | a <- attachments host, let reasons = issues a, not (null reasons)]
    grouped = Map.fromListWith (++) [(("reason", reason) : labels a, [time]) | a <- attachments host, Just times <- [Map.lookup (token a) current], (reason, time) <- Map.toList times]
    totals name help keep = family name help [(ls, length (filter keep members)) | (ls, members) <- Map.toList groups]
    byReason count = [(ls, count values) | (ls, values) <- Map.toList grouped]

-- Prometheus text, replaced atomically.
writeMetrics :: FilePath -> IO ()
writeMetrics path = do
  host <- collect
  now <- floor <$> getPOSIXTime
  let history = path ++ ".issues"
  previous <- fromMaybe Map.empty <$> readSaved 1 history
  let (current, summary) = attachmentMetrics host now previous
  unless (current == previous) (atomicWriteWithMode 0o600 history (encodeState 1 current))
  atomicWriteWithMode 0o644 path (BC.pack (metrics host ++ summary))

metrics :: Host -> String
metrics host =
  concat
    [ family "idr_mesh_workload_up" "Whether netd has the workload's mesh namespace up." $
        each (\w -> [([], flag (up w))]),
      family "idr_mesh_workload_active" "Whether the workload's unit runs." $
        each (\w -> [([], flag a) | a <- maybeToList (active w)]),
      family "idr_mesh_workload_ready" "Whether the workload is ready to accept new work." $
        each (\w -> [([], flag ok) | ok <- maybeToList (ready w)]),
      counter "idr_mesh_workload_restarts_total" "Restarts of the workload's unit after it exited, as after a crash." $
        each (\w -> [([], n) | n <- maybeToList (restarts w)]),
      family "idr_mesh_workload_registered" "Whether the agent holds the workload's registration in etcd." $
        each (\w -> [([], flag (isJust (instance' w)))]),
      family "idr_mesh_workload_singleton" "Whether only one elected candidate of the workload's service registers and runs at a time." $
        each (\w -> [([], flag (singleton w))]),
      family "idr_mesh_roll_phase" "Latest phase of a coordinated restart." $
        each (\w -> [([("phase", rollPhase result)], 1) | result <- maybeToList (roll w)]),
      family "idr_mesh_rollout_current" "Whether the workload's running invocation started with the definition that the system wants, and serves." $
        each (\w -> [([], flag (current r)) | r <- maybeToList (rollout w)]),
      family "idr_mesh_rollout_info" "The digests of the definition that the system wants for the workload and of the one that its running invocation started with." $
        each (\w -> [([("desired", fromMaybe "" (wanted r)), ("running", fromMaybe "" (running r))], 1) | r <- maybeToList (rollout w)]),
      family "idr_mesh_readiness_check_pass" "Whether a workload's named readiness check passed." $
        each (checkSamples . checks),
      family "idr_mesh_discovered_revision" "etcd revision of the workload's latest peer snapshot." $
        each (\w -> [([], fromInteger r) | Just r <- [discoveredRevision w]]),
      family "idr_mesh_applied_revision" "etcd revision of the desired state netd applied last." $
        each (\w -> [([], fromInteger r) | Just r <- [appliedRevision w]]),
      family "idr_mesh_peers" "Discovered peer instances, by whether their registration is in etcd." $
        each (\w -> [([("state", "present")], present (peers w)), ([("state", "absent")], absent (peers w))]),
      family "idr_mesh_wireguard_peers" "WireGuard peers installed for the workload." $
        each (\w -> [([], installed g) | Just g <- [wireguard w]]),
      family "idr_mesh_wireguard_recent_handshakes" "Installed peers with a handshake in the last 180 seconds." $
        each (\w -> [([], recentHandshakes g) | Just g <- [wireguard w]]),
      family "idr_mesh_psk_mismatches" "Installed peers whose PSK is not the agreed one." $
        each (\w -> [([], n) | Just n <- [pskMismatches w]]),
      family "idr_mesh_ignored_instances" "Registered peer instances beyond the workload's limit for their service, which it does not use." $
        each (\w -> [([], n) | Just n <- [ignoredInstances w]]),
      family "idr_mesh_peer_instances" "Distinct discovered instances of this peer service whose registration is in etcd." $ byPeer discovered,
      family "idr_mesh_peer_instance_limit" "Instance limit for this peer service." $ byPeer limit,
      family "idr_mesh_peer_instances_excluded" "Registered instances excluded by this peer service's limit." $ byPeer excluded,
      family "idr_mesh_denied_services" "Peer services that etcd does not let the agent read." $
        each (\w -> [([], length s) | Just s <- [deniedServices w]]),
      family "idr_mesh_pending_proposals" "Values of the workload's service whose proposal etcd has not stored yet." $
        each (\w -> [([], length p) | Just p <- [pendingProposals w]]),
      family "idr_mesh_missing_trust" "Trusted peer values of which the workload's bundle holds no certificate." $
        each (\w -> [([], length m) | Just m <- [missingTrust w]]),
      family "idr_mesh_reload_failed" "Whether the up workload's last reload failed." $
        each (\w -> [([], flag f) | f <- maybeToList (reloadFailed w)]),
      family "idr_mesh_firewall_outdated" "Whether the up workload's firewall is not that of the configuration." $
        each (\w -> [([], flag f) | Just f <- [firewallOutdated w]]),
      counter "idr_mesh_firewall_refused_total" "Packets from the mesh that the workload's firewall refused since its rules last changed." $
        each (\w -> [([], n) | Just n <- [firewallRefused w]]),
      family "idr_mesh_holdouts" "Instances that do not rely on the first certificate of a value of the workload's service yet." $
        each (\w -> [([("value", value)], length held) | Just byValue <- [holdouts w], (value, held) <- Map.toList byValue]),
      family "idr_mesh_unlisted" "Instances that rely on none of the certificates of a value of the workload's service." $
        each (\w -> [([("value", value)], length none) | Just byValue <- [unlisted w], (value, none) <- Map.toList byValue]),
      family "idr_mesh_public_addresses" "Public addresses the host advertises." $
        [([], maybe 0 length (publicAddresses host))],
      family "idr_mesh_unhealthy_endpoints" "Peer endpoints that fail their health check." $
        [([], length (unhealthyEndpoints host))],
      counter "idr_mesh_discovery_reads_total" "Reads of services' records from etcd: with whole services, of only what changed, or failed." $
        perMesh (\u -> [([("kind", "full")], fullReads u), ([("kind", "incremental")], incrementalReads u), ([("kind", "failed")], failedReads u)]),
      counter "idr_mesh_discovery_read_seconds_total" "Time that these reads took." $
        perMesh (\u -> [([], fromIntegral (readMicros u) / 1000000 :: Double)]),
      counter "idr_mesh_discovery_records_total" "Records that etcd sent for these reads." $
        perMesh (\u -> [([], readRecords u)]),
      counter "idr_mesh_etcd_logins_total" "Logins of the agent to etcd: with the password, or with the token of an earlier login." $
        perMesh (\u -> [([("kind", "new")], newLogins u), ([("kind", "reused")], reusedLogins u)])
    ]
  where
    flag b = if b then 1 else 0
    byPeer field = each (\w -> [([("peer", serviceIdText s)], field c) | Just cs <- [peerCapacity w], (s, c) <- Map.toList cs])
    details = [(NS.serviceName (A.workload (entry a)), w) | a <- attachments host, detailed a, Just w <- [sample a]]
    each series =
      [ (("workload", T.pack name) : ("service", serviceIdText (service w)) : labels, value)
      | (name, w) <- Map.toList (workloads host) ++ details,
        (labels, value) <- series w
      ]
    perMesh :: (Usage -> [([(Text, Text)], a)]) -> [([(Text, Text)], a)]
    perMesh series = [(("mesh", mesh) : labels, value) | (mesh, used) <- Map.toList (etcdUsage host), (labels, value) <- series used]
    checkSamples results =
      [ ([("check", name)], flag (state == "pass"))
      | byName <- maybeToList results,
        (name, state) <- Map.toList byName
      ]

family :: String -> String -> [([(Text, Text)], Int)] -> String
family = metric "gauge"

counter :: (Show a) => String -> String -> [([(Text, Text)], a)] -> String
counter = metric "counter"

metric :: (Show a) => String -> String -> String -> [([(Text, Text)], a)] -> String
metric kind name help samples =
  unlines $
    ["# HELP " ++ name ++ " " ++ help, "# TYPE " ++ name ++ " " ++ kind]
      ++ [name ++ labelSet labels ++ " " ++ show value | (labels, value) <- samples]
  where
    labelSet [] = ""
    labelSet labels = "{" ++ T.unpack (T.intercalate "," [k <> "=\"" <> escape v <> "\"" | (k, v) <- labels]) ++ "}"
    escape = T.concatMap (\c -> case c of '\\' -> "\\\\"; '"' -> "\\\""; '\n' -> "\\n"; _ -> T.singleton c)
