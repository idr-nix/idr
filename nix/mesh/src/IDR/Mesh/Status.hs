{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- Each workload's mesh state for operators and monitoring, read from what the
-- agent and netd keep under /run and from the workload's WireGuard link. It
-- needs root to read netd's state and to enter the workload namespaces.
module IDR.Mesh.Status (printStatus, writeMetrics) where

import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Generics (Generic)
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Addresses (addressesFile, addressesVersion)
import IDR.Mesh.Common (atomicWriteWithMode, listIfPresent, readSaved, trySync)
import IDR.Mesh.Converge (defaultMaxInstances, snapshotDirectory)
import IDR.Mesh.Firewall qualified as Firewall
import IDR.Mesh.Instance (registeredDirectory, registeredVersion)
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Netd.Shared qualified as Shared
import IDR.Mesh.PeerData (InstanceId, ServiceId, instanceIdText, serviceIdText)
import IDR.Mesh.Peers (snapshotVersion)
import IDR.Mesh.Probe (Target, unhealthyFile, unhealthyVersion)
import IDR.Mesh.Sharing (identityDirectory, proposalsDirectory)
import IDR.Mesh.WireGuard qualified as WG
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((<.>), (</>))

data Host = Host
  { publicAddresses :: Maybe [Text],
    unhealthyEndpoints :: [Target],
    workloads :: Map String Workload
  }
  deriving (Generic)

instance ToJSON Host

data Workload = Workload
  { service :: ServiceId,
    -- netd has its namespace up.
    up :: Bool,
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
    -- Peer services that etcd does not let the agent read.
    deniedServices :: Maybe [ServiceId],
    -- Values of its service whose proposal etcd has not stored yet.
    pendingProposals :: Maybe [Text],
    -- Trusted peer values, as "<service id>/<name>", of which its bundle holds
    -- no certificate.
    missingTrust :: Maybe [Text],
    -- Its unit runs, as systemd tells: not stopped, failed or restarting.
    active :: Maybe Bool,
    -- How often systemd restarted the unit after it exited, as after a crash.
    restarts :: Maybe Int,
    -- Only while the workload is up: its last reload failed, so it runs with
    -- older configuration or values.
    reloadFailed :: Maybe Bool,
    -- Only while the workload is up: its firewall is not that of the
    -- configuration, as when applying a deployment's rules failed.
    firewallOutdated :: Maybe Bool,
    -- New connections from the mesh that its firewall refused since its rules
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

-- Discovered peer instances, by whether their registration is in etcd.
data Peers = Peers {present :: Int, absent :: Int} deriving (Generic)

instance ToJSON Peers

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
  states <- Map.traverseWithKey (workload now) (Inventory.services inventory)
  addresses <- readSaved addressesVersion addressesFile
  unhealthy <- fromMaybe Set.empty <$> readSaved unhealthyVersion unhealthyFile
  pure
    Host
      { publicAddresses = addresses >>= parseMaybe (withObject "host addresses" (.: "publicAddresses")),
        unhealthyEndpoints = Set.toList unhealthy,
        workloads = states
      }

workload :: Integer -> String -> Inventory.Service -> IO Workload
workload now name declared = do
  status <- readSaved Netd.statusVersion (Netd.statusFile name) :: IO (Maybe Netd.Status)
  registered <- readSaved registeredVersion (registeredDirectory </> name) :: IO (Maybe InstanceId)
  snapshot <- readSaved snapshotVersion (snapshotDirectory </> name <.> "json") :: IO (Maybe Value)
  desired <- readSaved Netd.desiredVersion (Netd.appliedDirectory name </> "desired.json") :: IO (Maybe Value)
  psk <- readSaved Netd.pskStatusVersion (Netd.appliedDirectory name </> "psk.json") :: IO (Maybe [Value])
  proposals <- if null (Inventory.shared declared) then pure Nothing else Just <$> waitingProposals name declared
  trusted <- if all null (Inventory.trust declared) then pure Nothing else Just <$> Shared.trustedFingerprints name declared
  unit <- unitState name
  link <- case (status, NS.parseService name) of
    -- The workload can go down while this reads its link.
    (Just _, Right ns) -> either (const Nothing) Just <$> trySync (WG.readInterface ns (Inventory.ipv6Prefix declared))
    _ -> pure Nothing
  firewall <- case (status, NS.parseService name) of
    (Just _, Right ns) -> either (const Nothing) Just <$> trySync (Firewall.state ns)
    _ -> pure Nothing
  let presence = fromMaybe [] (snapshot >>= parseMaybe snapshotPresence)
      counts = Map.fromListWith (+) [(s, 1 :: Int) | s <- fromMaybe [] (snapshot >>= parseMaybe snapshotServices)]
      limit s = Map.findWithDefault defaultMaxInstances s (Inventory.maxInstances declared)
      ignored = sum [max 0 (n - limit s) | (s, n) <- Map.toList counts]
      recent p = maybe False (\at -> now - at < recentSeconds) (WG.handshake p)
      linkPeers = Map.elems . WG.peers <$> link
  pure
    Workload
      { service = Inventory.id declared,
        up = maybe False (const True) status,
        instance' = instanceIdText <$> registered,
        discoveredRevision = snapshot >>= parseMaybe revision,
        appliedRevision = desired >>= parseMaybe revision,
        peers = Peers (length (filter id presence)) (length (filter not presence)),
        wireguard = (\ps -> WireGuard (length ps) (length (filter recent ps))) <$> linkPeers,
        pskMismatches = length (mapMaybe (parseMaybe mismatch) (fromMaybe [] psk)) <$ status,
        ignoredInstances = ignored <$ snapshot,
        deniedServices = snapshot >>= parseMaybe snapshotDenied,
        pendingProposals = proposals,
        missingTrust = Map.keys . Map.filter null <$> trusted,
        active = (`elem` ["active", "reloading", "refreshing"]) . unitActive <$> unit,
        restarts = unit >>= unitRestarts,
        reloadFailed = (/= "success") . unitReload <$> (unit <* status),
        firewallOutdated = Firewall.outdated <$> firewall,
        firewallRefused = Firewall.refused <$> firewall,
        holdouts = ownValues snapshot "holdouts",
        unlisted = ownValues snapshot "unlisted"
      }
  where
    revision = withObject "mesh state" (.: "revision") :: Value -> Parser Integer
    snapshotPresence = withObject "mesh peer snapshot" $ \o ->
      o .: "peers" >>= traverse (withObject "mesh peer" (.: "registrationPresent"))
    snapshotServices = withObject "mesh peer snapshot" $ \o ->
      o .: "peers" >>= traverse (withObject "mesh peer" (.: "serviceId")) :: Parser [ServiceId]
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

-- What systemd tells of the workload's unit: its state, its automatic
-- restarts, and the result of its last reload, which systemd keeps until the
-- next reload or start. None when systemd does not tell.
data UnitState = UnitState {unitActive :: BC.ByteString, unitRestarts :: Maybe Int, unitReload :: BC.ByteString}

unitState :: String -> IO (Maybe UnitState)
unitState name = do
  (code, out) <- readProcessBytes CloseStderr "systemctl" ["show", "--property=ActiveState,NRestarts,ReloadResult", name ++ ".service"]
  let fields = Map.fromList [(key, BC.drop 1 value) | line <- BC.lines out, let (key, value) = BC.break (== '=') line]
      field key = Map.lookup (BC.pack key) fields
  pure $ case (code, field "ActiveState", field "ReloadResult") of
    (ExitSuccess, Just state, Just reload)
      | not (BC.null state) ->
          Just (UnitState state (field "NRestarts" >>= fmap fst . BC.readInt) reload)
    _ -> Nothing

printStatus :: IO ()
printStatus = collect >>= BLC.putStrLn . encode

-- Prometheus text for node-exporter's textfile collector, replaced atomically.
writeMetrics :: FilePath -> IO ()
writeMetrics path = do
  host <- collect
  atomicWriteWithMode 0o644 path (BC.pack (metrics host))

metrics :: Host -> String
metrics host =
  concat
    [ family "idr_mesh_workload_up" "Whether netd has the workload's mesh namespace up." $
        each (\w -> [([], flag (up w))]),
      family "idr_mesh_workload_active" "Whether the workload's unit runs." $
        each (\w -> [([], flag a) | Just a <- [active w]]),
      counter "idr_mesh_workload_restarts_total" "Restarts of the workload's unit after it exited, as after a crash." $
        each (\w -> [([], n) | Just n <- [restarts w]]),
      family "idr_mesh_workload_registered" "Whether the agent holds the workload's registration in etcd." $
        each (\w -> [([], flag (maybe False (const True) (instance' w)))]),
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
      family "idr_mesh_ignored_instances" "Discovered peer instances beyond the workload's limit for their service, which it does not use." $
        each (\w -> [([], n) | Just n <- [ignoredInstances w]]),
      family "idr_mesh_denied_services" "Peer services that etcd does not let the agent read." $
        each (\w -> [([], length s) | Just s <- [deniedServices w]]),
      family "idr_mesh_pending_proposals" "Values of the workload's service whose proposal etcd has not stored yet." $
        each (\w -> [([], length p) | Just p <- [pendingProposals w]]),
      family "idr_mesh_missing_trust" "Trusted peer values of which the workload's bundle holds no certificate." $
        each (\w -> [([], length m) | Just m <- [missingTrust w]]),
      family "idr_mesh_reload_failed" "Whether the up workload's last reload failed." $
        each (\w -> [([], flag f) | Just f <- [reloadFailed w]]),
      family "idr_mesh_firewall_outdated" "Whether the up workload's firewall is not that of the configuration." $
        each (\w -> [([], flag f) | Just f <- [firewallOutdated w]]),
      counter "idr_mesh_firewall_refused_total" "New connections from the mesh that the workload's firewall refused since its rules last changed." $
        each (\w -> [([], n) | Just n <- [firewallRefused w]]),
      family "idr_mesh_holdouts" "Instances that do not rely on the first certificate of a value of the workload's service yet." $
        each (\w -> [([("value", value)], length held) | Just byValue <- [holdouts w], (value, held) <- Map.toList byValue]),
      family "idr_mesh_unlisted" "Instances that rely on none of the certificates of a value of the workload's service." $
        each (\w -> [([("value", value)], length none) | Just byValue <- [unlisted w], (value, none) <- Map.toList byValue]),
      family "idr_mesh_public_addresses" "Public addresses the host advertises." $
        [([], maybe 0 length (publicAddresses host))],
      family "idr_mesh_unhealthy_endpoints" "Peer endpoints that fail their health check." $
        [([], length (unhealthyEndpoints host))]
    ]
  where
    flag b = if b then 1 else 0
    each sample =
      [ (("workload", T.pack name) : ("service", serviceIdText (service w)) : labels, value)
      | (name, w) <- Map.toList (workloads host),
        (labels, value) <- sample w
      ]

family, counter :: String -> String -> [([(Text, Text)], Int)] -> String
family = metric "gauge"
counter = metric "counter"

metric :: String -> String -> String -> [([(Text, Text)], Int)] -> String
metric kind name help samples =
  unlines $
    ["# HELP " ++ name ++ " " ++ help, "# TYPE " ++ name ++ " " ++ kind]
      ++ [name ++ labelSet labels ++ " " ++ show value | (labels, value) <- samples]
  where
    labelSet [] = ""
    labelSet labels = "{" ++ T.unpack (T.intercalate "," [k <> "=\"" <> escape v <> "\"" | (k, v) <- labels]) ++ "}"
    escape = T.concatMap (\c -> case c of '\\' -> "\\\\"; '"' -> "\\\""; '\n' -> "\\n"; _ -> T.singleton c)
