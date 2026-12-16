{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.Peers (Discovery (..), Pool, newPool, discover, snapshotVersion) where

import Control.Concurrent (MVar, forkIO, modifyMVar, newMVar, threadDelay)
import Control.Concurrent.Async (Async, async, asyncWithUnmask, cancel, waitCatchSTM)
import Control.Concurrent.STM qualified as STM
import Control.Exception qualified as IO
import Control.Monad (filterM, guard, join, mfilter, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseEither, parseMaybe)
import Data.ByteString qualified as BS
import Data.Either (lefts, rights)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (sortOn, (\\))
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Effectful
import Effectful.Exception (bracket)
import IDR.Common.Certificate qualified as Certificate
import IDR.Mesh.Common (atomicWrite, encodeState, readStateWith, trySync)
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Types (leaseNumber, toRevision)
import IDR.Mesh.PeerData
import IDR.Mesh.Readiness qualified as R
import MAlonzo.Code.IDR.Mesh.Foreign qualified as Retention
import Text.Read (readMaybe)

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
    cache :: FilePath,
    registry :: Maybe T.Text,
    acceptLegacy :: Bool
  }

-- The registrar has exactly one connector (and credential) for a mesh
-- prefix. Pool only observations. Each subscriber keeps its own key, grants,
-- outage history and cached files. A workload that follows values of its own
-- service has a feed to itself: they count as fresh only once read since its
-- namespace came up.
type Group = (MeshPrefix, ServiceId, [ServiceId], Maybe PublicKey)

newtype Pool = Pool (MVar (Map.Map Group (Int, Feed)))

data Feed = Feed (Async ()) (STM.TVar (Maybe View))

data View = View E.Revision [ServiceId] (Discovery -> Maybe Snapshot -> Snapshot)

newPool :: IO Pool
newPool = Pool <$> newMVar Map.empty

discover :: (IOE :> es) => Pool -> E.Connector -> Discovery -> (Snapshot -> Eff es ()) -> Eff es () -> Eff es ()
discover (Pool groups) server d publish fresh = do
  saved <- liftIO (retained d)
  mapM_ publish saved
  bracket (liftIO acquire) (const (liftIO release)) $ \(Feed reader latest) -> do
    let next seen = do
          found <- STM.readTVar latest
          case found of
            Just v@(View revision _ _) | Just revision /= seen -> pure v
            _ -> STM.retry
        ended = waitCatchSTM reader >>= either STM.throwSTM (const (STM.throwSTM (userError "Mesh discovery stopped")))
        deliver seen previous = do
          View revision denied select <- liftIO (STM.atomically (next seen `STM.orElse` ended))
          let current = select d previous
              -- A watch can advance for a different replica of this service.
              unchanged old = snapRevision old <= revision && old == current {snapRevision = snapRevision old}
          kept <- case previous of
            Just old | unchanged old -> pure old
            _ -> liftIO (saveSnapshot d current) >> publish current >> pure current
          unless (null denied) . liftIO . fail $
            "No etcd access to mesh services " ++ unwords (map (T.unpack . serviceIdText) denied)
          when (seen == Nothing) fresh
          deliver (Just revision) (Just kept)
    deliver Nothing saved
  where
    group = (prefix d, own d, declared d, localKey d <$ guard (any ((== own d) . fst) (sharing d)))
    acquire = modifyMVar groups $ \active -> case Map.lookup group active of
      Just (n, feed) -> pure (Map.insert group (n + 1, feed) active, feed)
      Nothing -> do
        latest <- STM.newTVarIO Nothing
        reader <- asyncWithUnmask $ \unmask -> unmask (answering latest (E.withMeshEtcd server (watchPeers d latest)))
        let feed = Feed reader latest
        pure (Map.insert group (1, feed) active, feed)
    release = do
      stopped <- modifyMVar groups $ \active -> case Map.lookup group active of
        Just (1, Feed reader _) -> pure (Map.delete group active, Just reader)
        Just (n, feed) -> pure (Map.insert group (n - 1, feed) active, Nothing)
        Nothing -> fail "Missing mesh discovery subscription"
      mapM_ cancel stopped

-- The first read is answered within a minute, or the feed ends and its
-- subscribers start a new one: a request that etcd's proxy took before it
-- reached etcd, as right after a machine started, may never be answered.
-- The deadline is the feed's own, as subscribers that joined at different
-- times would keep a stuck one alive for each other. The reader that is
-- given up ends apart: it may be closing a connection that does not answer
-- either.
answering :: STM.TVar (Maybe View) -> IO () -> IO ()
answering latest work = IO.mask $ \restore -> do
  late <- STM.registerDelay 60000000
  reader <- async (restore work)
  let abandon = forkIO (cancel reader)
      overdue = do
        due <- STM.readTVar late
        found <- STM.readTVar latest
        STM.check (due && isNothing found)
  outcome <- restore (STM.atomically ((Just <$> waitCatchSTM reader) `STM.orElse` (Nothing <$ overdue))) `IO.onException` abandon
  case outcome of
    Just ended -> either IO.throwIO pure ended
    Nothing -> abandon >> fail "etcd did not answer the first read of the peers within a minute"

-- See `encodeState`.
snapshotVersion :: Int
snapshotVersion = 1

retained :: Discovery -> IO (Maybe Snapshot)
retained d = join <$> readStateWith snapshotVersion (parseScopedSnapshot (prefix d) (localKey d)) (cache d)

watchedServices :: Discovery -> [ServiceId]
watchedServices d = Set.toList (Set.fromList (own d : declared d))

data Observation
  = Registered E.LeaseId Peer
  | Authorities (Map.Map T.Text Integer)
  | Attested E.LeaseId T.Text Integer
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
            lease <- maybe (Left "Mesh registration without a lease") Right (E.entryLease entry)
            value <- eitherDecodeStrict' bytes
            Registered lease <$> parseEither (parseRegistration mesh service i rev) value
      pure (either (const (Left (service, i, Nothing))) Right registration)
    ["health", rawId] -> do
      i <- hush (parseInstanceId rawId)
      lease <- E.entryLease entry
      Right . Health service i lease <$> decodeStrict' bytes
    "turns" : "restart" : suffix' -> do
      _ <- E.entryLease entry
      value <- decodeStrict' bytes
      turn <- parseMaybe R.parseDrain value
      guard (null suffix' || suffix' == [instanceIdText (R.instanceId turn)])
      pure (Right (Draining service turn))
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

-- A registration cannot choose its own identity. Only the assigned role
-- writes in its proof prefix, and etcd checks the keys sharing the lease.
credential :: T.Text -> E.Entry -> Maybe (Either Malformed Observation)
credential root e = do
  part <- T.stripPrefix root (E.entryKey e)
  case T.splitOn "/" part of
    ["accounts"] -> do
      value <- decodeStrict' (E.entryValue e)
      Right . Authorities <$> parseMaybe (withObject "mesh account epochs" (.: "epochs")) value
    ["proofs", account, generation, suffix] -> do
      lease <- E.entryLease e
      guard (suffix == T.pack (show (leaseNumber lease)) && BS.null (E.entryValue e))
      epoch <- readMaybe (T.unpack generation)
      pure (Right (Attested lease account epoch))
    _ -> Nothing

-- Different prefixes have independent watch streams. Use their events as
-- triggers, then read all changes at one revision for PSK agreement.
watchPeers :: Discovery -> STM.TVar (Maybe View) -> E.Client -> IO ()
watchPeers d latest client = do
  first <- toRevision 1
  let watched = watchedServices d
      path = servicePrefix (prefix d)
      query s = (path s, decodeEntry (prefix d) s)
      control = [(root, credential root) | Just root <- [registry d]]
      readAll c services = E.readIndex c (map query services ++ control)
      readable c s = either (not . E.permissionDenied) (const True) <$> trySync (E.readPrefix c (path s))
      refresh c previous event = do
        attempt <- trySync (readAll c watched previous)
        (index, denied) <- case attempt of
          Right index -> pure (index, [])
          Left err | E.permissionDenied err -> do
            permitted <- filterM (readable c) watched
            index <- readAll c permitted Nothing
            pure (index, watched \\ permitted)
          Left err -> IO.throwIO err
        let revision = E.indexRevision index
        when (any (> revision) event) $ fail "Etcd snapshot is behind its watch event"
        let entries = E.indexValues index
            observations = rights entries
        roster <- case (registry d, [accounts | Authorities accounts <- observations]) of
          (Nothing, _) -> pure Nothing
          (_, [accounts]) -> pure (Just accounts)
          _ -> fail "No complete mesh registration roster"
        let view = prepare d first (E.clusterId client) revision denied roster observations (Set.fromList (lefts entries))
        STM.atomically (STM.writeTVar latest (Just view))
        unless (null denied) (fail "Mesh service access denied")
        pure index
  index <- refresh client Nothing Nothing >>= newIORef
  let checkpoint = E.indexRevision <$> readIORef index
      update c events = do
        previous <- readIORef index
        let newer = filter (> E.indexRevision previous) (map snd events)
        unless (null newer) $ do
          -- One quorum read covers a burst of registrations and reports.
          threadDelay 40000
          refresh c (Just previous) (Just (maximum newer)) >>= writeIORef index
  E.watch client checkpoint (map path watched ++ map fst control) update

-- Build the indexes once per revision. A replica need not scan its own
-- service except when that service is also its peer or shares a value.
prepare :: Discovery -> E.Revision -> E.ClusterId -> E.Revision -> [ServiceId] -> Maybe (Map.Map T.Text Integer) -> [Observation] -> Set.Set Malformed -> View
prepare group first cluster revision denied roster records malformed = View revision denied select
  where
    proofs = Map.fromListWith (++) [(l, [(a, n)]) | Attested l a n <- records]
    endorsed lease = case Map.lookup lease proofs of
      Just [identity] -> Just identity
      _ -> Nothing
    authorized p = case roster of
      Nothing -> True
      Just allowed -> case peerAuthority p of
        Nothing -> acceptLegacy group
        Just (a, generation) -> Map.lookup a allowed == Just generation
    fresh = [p | Registered lease peer <- records, let p = observed lease peer, authorized p]
    health = Map.fromList [((s, i), (l, h)) | Health s i l h <- records]
    drains = Map.fromList [((s, R.instanceId turn), turn) | Draining s turn <- records]
    observed lease p =
      p
        { peerAuthority = endorsed lease,
          peerReadiness =
            let report = do
                  (l, h) <- Map.lookup (peerSlot p) health
                  guard (l == lease && R.owner h == peerPublicKey p)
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
    services = Set.fromList (declared group)
    stillDeclared p = Set.member (peerServiceId p) services
    others = filter stillDeclared fresh
    locals = [p | p <- fresh, peerServiceId p == own group, valid p]
    byKey = Map.fromListWith (flip const) [(peerPublicKey p, p) | p <- locals]
    retirements = [r | Retired r <- records, Set.member (retirementServiceId r) services]
    barriers = Map.fromList [((retirementServiceId r, retirementInstanceId r, retirementPublicKey r), retirementRevision r) | r <- retirements]
    retired p = any (>= peerRevision p) (Map.lookup (peerServiceId p, peerInstanceId p, peerPublicKey p) barriers)
    sharedValues = Map.fromList [((s, n), v) | Shared s n v <- records]
    -- Another cluster's revisions are not comparable, nor are revisions from
    -- before a cluster was restored to an older one. Such a snapshot's peers
    -- stay, absent, until the cluster registers them again, and count as older
    -- than any of its revisions, so a saved snapshot stays readable. A restore
    -- that keeps revisions comparable passes `--bump-revision` and
    -- `--mark-compacted` to `etcdutl snapshot restore`: watches then end as
    -- compacted and discovery starts over. Without them, a restored cluster
    -- reuses revisions, and this only helps until it passes the old ones.
    earliest p = p {peerRevision = first}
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
    select d previous =
      Snapshot cluster revision self peers retirements shared (Set.fromList denied) relied holdouts unlisted
      where
        carried = adopt <$> previous
        -- A malformed slot also drops the cached peer it held.
        admissible p =
          authorized p
            && valid p
            && peerPublicKey p /= localKey d
            && stillDeclared p
            && Map.findWithDefault 0 (peerPublicKey p) claims <= 1
        keyUnclaimed p = Map.notMember (peerPublicKey p) claims
        addressUnclaimed p = Set.notMember (peerAddress p) freshAddresses
        -- A lost registration keeps its last known readiness during an outage.
        markAbsent p = p {peerPresent = False}
        reconcile =
          Retention.reconcile () admissible stillDeclared keyUnclaimed addressUnclaimed markAbsent
        peers = map keepName $ filter (not . retired) (reconcile others (foldMap snapPeers carried))
        self = case Map.lookup (localKey d) byKey of
          Just p -> Just p
          Nothing -> markAbsent <$> mfilter authorized (carried >>= snapSelf)
        shared =
          Map.restrictKeys
            (Map.union sharedValues (Map.filterWithKey unread (foldMap snapShared carried)))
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
        instances = locals ++ peers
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
