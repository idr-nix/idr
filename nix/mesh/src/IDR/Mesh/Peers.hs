{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.Peers (Discovery (..), discover, snapshotVersion) where

import Control.Monad (filterM, guard, join, mfilter, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseEither, parseMaybe)
import Data.ByteString qualified as BS
import Data.Either (lefts, rights)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (find, sortOn, (\\))
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Effectful
import Effectful.Exception (throwIO, trySync)
import IDR.Common.Certificate qualified as Certificate
import IDR.Mesh.Common (atomicWrite, encodeState, readStateWith)
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Config (Server)
import IDR.Mesh.Etcd.Effect
import IDR.Mesh.Etcd.Types (toRevision)
import IDR.Mesh.PeerData
import IDR.Mesh.Readiness qualified as R
import MAlonzo.Code.IDR.Mesh.Foreign qualified as Retention

-- A workload watches its declared peer services and its own service, whose
-- registration carries the PSK adverts it published.
data Discovery = Discovery
  { prefix :: MeshPrefix,
    localKey :: PublicKey,
    own :: ServiceId,
    declared :: [ServiceId],
    -- The shared values it follows, of its own service and of peers.
    sharing :: Set.Set (ServiceId, T.Text),
    -- The retained snapshot.
    cache :: FilePath
  }

-- Publishes the retained snapshot first, so peers stay usable while etcd is
-- unreachable, and then every refresh. It runs until the watch fails.
-- `fresh` runs once the first read from etcd has given a snapshot.
discover :: (IOE :> es) => Server -> Discovery -> (Snapshot -> Eff es ()) -> Eff es () -> Eff es ()
discover server d publish fresh = do
  previous <- liftIO (retained d)
  mapM_ publish previous
  withEtcd (E.withMeshEtcd server) $ do
    initial <- refreshSnapshot d (raise . publish) previous Nothing
    raise fresh
    watchPeers d (raise . publish) initial

-- See `encodeState`.
snapshotVersion :: Int
snapshotVersion = 1

retained :: Discovery -> IO (Maybe Snapshot)
retained d = join <$> readStateWith snapshotVersion (parseScopedSnapshot (prefix d) (localKey d)) (cache d)

watchedServices :: Discovery -> [ServiceId]
watchedServices d = Set.toList (Set.fromList (own d : declared d))

data Observation
  = Registered Peer
  | Retired Retirement
  | Shared ServiceId T.Text SharedValue
  | Health ServiceId InstanceId E.LeaseId R.Report
  | Draining ServiceId R.Drain

-- A malformed record: a whole registration slot, or one key in that slot.
type Malformed = (ServiceId, InstanceId, Maybe PublicKey)

-- Keys outside the mesh layout name no record and are ignored. A malformed
-- record yields what it names.
decodeEntry :: MeshPrefix -> ServiceId -> E.Entry -> Maybe (Either Malformed Observation)
decodeEntry mesh service entry = do
  suffix <- T.stripPrefix (servicePrefix mesh service) (E.entryKey entry)
  case T.splitOn "/" suffix of
    ["instances", rawId] -> do
      -- Links on a machine use the local instance, which no registration claims.
      i <- mfilter (/= localInstance) (hush (parseInstanceId rawId))
      let registration = do
            unless (isJust (E.entryLease entry)) (Left "Mesh registration without a lease")
            value <- eitherDecodeStrict' bytes
            parseEither (parseRegistration mesh service i rev) value
      pure (either (const (Left (service, i, Nothing))) (Right . Registered) registration)
    ["health", rawId] -> do
      i <- hush (parseInstanceId rawId)
      lease <- E.entryLease entry
      Right . Health service i lease <$> decodeStrict' bytes
    ["turns", "restart"] -> do
      _ <- E.entryLease entry
      value <- decodeStrict' bytes
      Right . Draining service <$> parseMaybe R.parseDrain value
    ["retirements", rawId, keyId] -> do
      i <- hush (parseInstanceId rawId)
      key <- hush (publicKeyFromHex keyId)
      pure $
        if BS.null bytes
          then Right (Retired (Retirement service i (meshAddress mesh service i) key rev))
          else Left (service, i, Just key)
    -- A value that is not JSON is the string of its bytes, so that its owner,
    -- who reads its revision, can replace it.
    ["shared", name] -> do
      let value = either (const (String (TE.decodeUtf8With lenientDecode bytes))) id (eitherDecodeStrict' bytes)
      pure (Right (Shared service name (SharedValue value rev)))
    _ -> Nothing
  where
    rev = E.entryRevision entry
    bytes = E.entryValue entry
    hush = either (const Nothing) Just

-- Reads every watched service at one revision and keeps what retention allows.
refreshSnapshot ::
  (Etcd :> es, IOE :> es) =>
  Discovery ->
  (Snapshot -> Eff es ()) ->
  Maybe Snapshot ->
  Maybe E.Revision ->
  Eff es Snapshot
refreshSnapshot d publish previous eventRevision = do
  (revision, services, denied) <- readServices d
  when (any (> revision) eventRevision) $ liftIO (fail "Etcd snapshot is behind its watch event")
  cluster <- clusterId
  first <- liftIO (toRevision 1)
  -- Another cluster's revisions are not comparable, nor are revisions from
  -- before a cluster was restored to an older one. Such a snapshot's peers
  -- stay, absent, until the cluster registers them again, and count as older
  -- than any of its revisions, so a saved snapshot stays readable. A restore
  -- that keeps revisions comparable passes `--bump-revision` and
  -- `--mark-compacted` to `etcdutl snapshot restore`: watches then end as
  -- compacted and discovery starts over. Without them, a restored cluster
  -- reuses revisions, and this only helps until it passes the old ones.
  let earliest p = p {peerRevision = first}
      adopt s
        | snapCluster s == cluster && snapRevision s <= revision = s
        | otherwise =
            Snapshot
              cluster
              first
              (earliest <$> snapSelf s)
              (map earliest (snapPeers s))
              []
              -- Shared values have no revision to carry; netd keeps the files
              -- of services that cannot be read.
              Map.empty
              Set.empty
              Map.empty
              Map.empty
              Map.empty
      carried = adopt <$> previous
  let decodeService (service, entries) = mapMaybe (decodeEntry (prefix d) service) entries
      decoded = concatMap decodeService services
      snapshot = retain d cluster revision denied (rights decoded) (Set.fromList (lefts decoded)) carried
  liftIO (saveSnapshot d snapshot)
  publish snapshot
  -- Discovery restarts until it may read every watched service again.
  unless (null denied) . liftIO . fail $
    "No etcd access to mesh services " ++ unwords (map (T.unpack . serviceIdText) denied)
  pure snapshot

-- Reads the watched services at one revision. A service the agent may not
-- read, for example while its role is updated, is left out; retention then
-- keeps its peers, absent, as after a lost registration. Returns those
-- services too.
readServices ::
  (Etcd :> es, IOE :> es) =>
  Discovery ->
  Eff es (E.Revision, [(ServiceId, [E.Entry])], [ServiceId])
readServices d = do
  let serviceEntries s = (s,) <$> E.prefix (servicePrefix (prefix d) s)
      readAll services = readSnapshot (traverse serviceEntries services)
      readable s = either (not . E.permissionDenied) (const True) <$> trySync (readAll [s])
      watched = watchedServices d
  attempt <- trySync (readAll watched)
  case attempt of
    Right (revision, services) -> pure (revision, services, [])
    Left err | E.permissionDenied err -> do
      permitted <- filterM readable watched
      (revision, services) <- readAll permitted
      pure (revision, services, watched \\ permitted)
    Left err -> throwIO err

-- The Agda reconciliation kernel selects peers before the cache is sorted for
-- publication. Malformed slots, keys claimed twice and retired peers fail
-- closed; retirement markers stay as evidence for consumers. The own
-- registration is kept, marked absent, while etcd no longer lists it. Shared
-- values of services that could not be read stay as they were.
retain ::
  Discovery ->
  E.ClusterId ->
  E.Revision ->
  [ServiceId] ->
  [Observation] ->
  Set.Set Malformed ->
  Maybe Snapshot ->
  Snapshot
retain d cluster revision denied records malformed previous =
  Snapshot cluster revision self peers retirements shared (Set.fromList denied) relied holdouts unlisted
  where
    fresh = [observed p | Registered p <- records]
    health = Map.fromList [((s, i), h) | Health s i _ h <- records]
    drains = Map.fromList [((s, R.instanceId turn), turn) | Draining s turn <- records]
    -- A lost registration keeps its last known state during a control-plane
    -- outage.
    observed p =
      p
        { peerReadiness =
            if not (peerPresent p)
              then peerReadiness p
              else
                let report = do
                      h <- Map.lookup (peerSlot p) health
                      guard (R.owner h == peerPublicKey p)
                      pure h
                    status = if peerHealthChecked p then maybe R.unknown R.readiness report else R.ready
                    isDraining t = R.publicKey t == peerPublicKey p && maybe True (== R.oldInvocation t) (report >>= R.invocation)
                 in if any isDraining (Map.lookup (peerSlot p) drains) then status {R.state = "draining"} else status
        }
    valid p =
      let (service, i) = peerSlot p
          slot key = (service, i, key)
       in all ((`Set.notMember` malformed) . slot) [Nothing, Just (peerPublicKey p)]
    claims = Map.fromListWith (+) [(peerPublicKey p, 1 :: Int) | p <- fresh]
    freshAddresses = Set.fromList (map peerAddress fresh)
    freshNames = Set.fromList [(peerServiceId p, n) | p <- fresh, Just n <- [peerInstanceName p]]
    -- A replacement can have a new key and a new address. It supersedes
    -- the cached mapping of the same name even after an unclean stop.
    keepName p = case peerInstanceName p of
      Just n | not (peerPresent p) && Set.member (peerServiceId p, n) freshNames -> p {peerInstanceName = Nothing}
      _ -> p
    services = Set.fromList (declared d)
    stillDeclared p = Set.member (peerServiceId p) services
    -- A malformed slot also drops the cached peer it held.
    admissible p =
      valid p
        && peerPublicKey p /= localKey d
        && stillDeclared p
        && Map.findWithDefault 0 (peerPublicKey p) claims <= 1
    keyUnclaimed p = Map.notMember (peerPublicKey p) claims
    addressUnclaimed p = Set.notMember (peerAddress p) freshAddresses
    markAbsent p = observed (p {peerPresent = False})
    reconcile =
      Retention.reconcile () admissible stillDeclared keyUnclaimed addressUnclaimed markAbsent
    peers = map keepName $ filter (not . peerRetired retirements) (reconcile fresh (foldMap snapPeers previous))
    ownRegistration p = peerServiceId p == own d && peerPublicKey p == localKey d
    self = case find (\p -> ownRegistration p && valid p) fresh of
      Just p -> Just p
      Nothing -> markAbsent <$> (previous >>= snapSelf)
    -- Markers expire after every connected host has applied them, so the cache
    -- mirrors the markers that etcd still holds.
    retirements = [r | Retired r <- records]
    shared =
      Map.restrictKeys
        (Map.union (Map.fromList [((s, n), v) | Shared s n v <- records]) (Map.filterWithKey unread (foldMap snapShared previous)))
        (sharing d)
    unread (service, _) _ = service `elem` denied
    -- On each value the service shares, the reports of its own instances and
    -- of its peers', also of peers kept while their registration is gone,
    -- which may still run; unknown while a service cannot be read.
    reporting
      | not (null denied) = []
      | otherwise =
          [ (name, [(p, r) | p <- instances, Just r <- [Map.lookup key (peerReports p)]])
          | (service, name) <- Set.toList (sharing d),
            service == own d,
            let key = serviceIdText (own d) <> "/" <> name
          ]
    instances = [p | p <- fresh, valid p, peerServiceId p == own d] ++ peers
    relied = Map.fromList [(name, foldr1 Set.intersection (map snd reports)) | (name, reports@(_ : _)) <- reporting]
    -- Against each value's certificates: the instances whose report lacks the
    -- first one, and among them those whose report has none of them.
    standing =
      [ (name, who (Set.notMember current), who (\r -> all (`Set.notMember` r) listed))
      | (name, reports) <- reporting,
        Just v <- [Map.lookup (own d, name) shared],
        let listed = map (Certificate.fingerprintText . Certificate.fingerprint) (Certificate.listed (sharedValue v))
            who lacking = Set.toList (Set.fromList [label p | (p, r) <- reports, lacking r]),
        current : _ <- [listed]
      ]
    holdouts = Map.fromList [(name, held) | (name, held, _) <- standing]
    unlisted = Map.fromList [(name, none) | (name, _, none) <- standing]
    label p = serviceIdText (peerServiceId p) <> "/" <> instanceIdText (peerInstanceId p)

saveSnapshot :: Discovery -> Snapshot -> IO ()
saveSnapshot d s = do
  atomicWrite (cache d) . encodeState snapshotVersion $
    object
      [ "ipv6Prefix" .= prefix d,
        "ownPublicKey" .= localKey d,
        "clusterId" .= snapCluster s,
        "revision" .= snapRevision s,
        "self" .= snapSelf s,
        "peers" .= sortOn peerSlot (snapPeers s),
        "retirements" .= snapRetirements s,
        "shared"
          .= [ object ["serviceId" .= service, "name" .= name, "value" .= sharedValue v, "revision" .= sharedRevision v]
             | ((service, name), v) <- Map.toList (snapShared s)
             ],
        "unread" .= Set.toList (snapUnread s),
        "holdouts" .= snapHoldouts s,
        "unlisted" .= snapUnlisted s
      ]

-- Each event newer than the latest snapshot triggers a full refresh.
watchPeers ::
  (Etcd :> es, IOE :> es) =>
  Discovery ->
  (Snapshot -> Eff es ()) ->
  Snapshot ->
  Eff es ()
watchPeers d publish initial = do
  latest <- liftIO (newIORef initial)
  let prefixes = map (servicePrefix (prefix d)) (watchedServices d)
      update events = do
        current <- liftIO (readIORef latest)
        let newer = filter (> snapRevision current) (map snd events)
        unless (null newer) $ do
          next <- refreshSnapshot d publish (Just current) (Just (maximum newer))
          liftIO (writeIORef latest next)
  watch (snapRevision <$> liftIO (readIORef latest)) prefixes update
