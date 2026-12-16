{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- Registration and retirement of mesh instances. The agent runs one
-- registration per up workload; each workload's journal is changed only under
-- its lock.
module IDR.Mesh.Instance
  ( Registrar (..),
    Cluster (..),
    readClusters,
    clusterOf,
    Registration (..),
    Published (..),
    Registering,
    register,
    retire,
    registeredDirectory,
    registeredVersion,
  )
where

import Control.Concurrent.STM (TVar, readTVar, retry)
import Control.Monad (filterM, forM, forM_, forever, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Effectful
import Effectful.Concurrent (Concurrent, threadDelay)
import Effectful.Concurrent.Async (concurrently_, race)
import Effectful.Concurrent.STM (atomically, newTVarIO, readTVarIO)
import Effectful.Exception (finally, trySync)
import Effectful.Reader.Static (Reader, asks)
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common (atomicWrite, describe, encodeState, listIfPresent, readJson, removeIfExists)
import IDR.Mesh.Common qualified as Common
import IDR.Mesh.Duration (Seconds, bootMicros, parseSeconds, secondsValue)
import IDR.Mesh.Effects
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Config (Server (..))
import IDR.Mesh.Etcd.Effect
import IDR.Mesh.Instance.Journal
import IDR.Mesh.Instance.Readiness qualified as Readiness
import IDR.Mesh.Instance.Registry
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.PeerData qualified as Peer
import IDR.Mesh.Transport (Transport)
import IDR.Mesh.UnitState (UnitState)
import System.Directory (createDirectoryIfMissing, doesFileExist, removePathForcibly)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (isAbsolute, (</>))
import UnliftIO.Async (pooledForConcurrentlyN)

data Registrar = Registrar
  { healthPort :: Int,
    queryUnit :: String -> IO (Maybe UnitState),
    inventoryOf :: IO Inventory.Inventory,
    changes :: A.Changes,
    -- The etcd clusters, by the prefix of the mesh each one holds.
    clusters :: Map Peer.MeshPrefix Cluster
  }

data Cluster = Cluster {leaseTTL :: Seconds, server :: E.Connector, registrationProof :: Maybe (Text, Text), allowLegacy :: Bool, nameIndex :: Names, starting :: Common.Slots}

-- The agent's etcd clusters, each with the file that holds its password.
readClusters :: FilePath -> IO (Map Peer.MeshPrefix Cluster)
readClusters file = do
  listed <- readJson file >>= either fail pure . parseEither (mapM cluster)
  let prefixes = [prefix | (prefix, _, _, _, _) <- listed]
  unless (Peer.unique prefixes) $ fail "Each mesh prefix needs its own etcd cluster"
  fmap Map.fromList $ forM listed $ \(prefix, ttl, config, proof, legacy) -> do
    connector <- E.prepare config
    names <- newNames
    (prefix,) . Cluster ttl connector proof legacy names <$> Common.newSlots
  where
    cluster = withObject "mesh etcd cluster" $ \o -> do
      prefix <- o .: "ipv6Prefix"
      ttl <- o .: "leaseTTLSeconds" :: Parser Integer
      lease <- either fail pure (parseSeconds 1 9_000_000_000 (show ttl))
      passwordFile <- o .: "passwordFile"
      unless (isAbsolute passwordFile) $ fail "Expected an absolute mesh etcd password path"
      endpoint <- o .: "endpoint"
      user <- o .: "username"
      alternate <- o .:? "alternate"
      forM_ alternate $ \(other, path) ->
        unless (other /= user && not (null other) && isAbsolute path) $ fail "Invalid mesh etcd password overlap"
      proof <-
        o .:? "registration"
          >>= traverse
            ( withObject "registration proof" $ \r -> do
                base <- r .: "root"
                account <- r .: "account"
                epoch <- r .: "epoch" :: Parser Integer
                pure (base, base <> "proofs/" <> account <> "/" <> T.pack (show epoch) <> "/")
            )
      legacy <- o .:? "acceptLegacyRegistrations" .!= False
      pure (prefix, lease, Server endpoint user passwordFile alternate, proof, legacy)

-- The etcd cluster that holds a mesh.
clusterOf :: (Reader Registrar :> es, IOE :> es) => Peer.MeshPrefix -> Eff es Cluster
clusterOf prefix = do
  found <- asks (Map.lookup prefix . clusters)
  maybe (liftIO (fail ("No etcd cluster holds mesh prefix " ++ T.unpack (Peer.meshPrefixText prefix)))) pure found

-- Only identity or participation changes need a new lease. Replacing
-- the lease on a peer edit would invalidate a running unit's report.
data Registration = Registration
  { mesh :: Peer.MeshPrefix,
    declared :: Peer.ServiceId,
    workloadKey :: Peer.PublicKey,
    singleton :: Maybe Inventory.Singleton,
    healthChecked :: Bool,
    instanceName :: Maybe Peer.InstanceName,
    initialInstance :: Maybe Text
  }
  deriving (Eq)

-- What a registration publishes besides its key. A change updates the
-- registration in place, on its lease.
data Published = Published
  { port :: Int,
    declaredPeers :: Set Peer.ServiceId,
    adverts :: Map Peer.ServiceId Peer.Advert,
    addresses :: [Text],
    -- What the instance relies on of shared values; see `Peer.peerReports`.
    reports :: Map Text [Text],
    -- See `Peer.peerWeight`.
    weight :: Int,
    -- Of this machine, once idr-connectivity provides one.
    transport :: Maybe Transport
  }
  deriving (Eq)

type Registering es =
  ( Reader Registrar :> es,
    Locks :> es,
    Log :> es,
    Concurrent :> es,
    IOE :> es
  )

-- Journals and instance IDs survive reboots. Keys do not.
stateRoot :: FilePath
stateRoot = "/var/lib/idr-mesh-agent"

stateOf, journalOf, idFileOf, markerOf :: String -> FilePath
stateOf name = stateRoot </> name
journalOf name = stateOf name </> "registrations"
idFileOf name = stateOf name </> "instance-id"
markerOf name = registeredDirectory </> name

-- Each registered workload's file holds its instance ID.
registeredDirectory :: FilePath
registeredDirectory = "/run/idr-mesh-agent/registered"

-- See `encodeState`.
registeredVersion :: Int
registeredVersion = 1

-- Registers one workload until cancelled, retrying after failures.
register :: (Registering es) => NS.Workload -> Registration -> TVar Published -> Eff es a
register ns registration published =
  forever attempt `finally` liftIO (removeIfExists (markerOf name))
  where
    name = NS.serviceName ns
    -- The registration of an attachment fails when netd starts to remove it,
    -- before the agent stops this worker.
    removed
      | isJust (A.slot name) = either (const False) isNothing <$> trySync (liftIO (A.current name))
      | otherwise = pure False
    attempt = do
      result <- trySync (registerOnce ns registration published)
      either (\err -> removed >>= \gone -> unless gone (logFailure name err)) pure result
      case (singleton registration, result) of
        (Just _, Right ()) -> threadDelay 2000000 -- A candidate waiting for the slot.
        (Just _, Left _) -> threadDelay 10000000 -- Give a healthy standby time to claim it.
        _ -> threadDelay 5000000

registerOnce :: (Registering es) => NS.Workload -> Registration -> TVar Published -> Eff es ()
registerOnce ns registration published = do
  query <- asks queryUnit
  records <- asks changes
  inventoryNow <- asks inventoryOf
  Cluster {server, leaseTTL = clusterTTL, registrationProof, nameIndex, starting} <- clusterOf prefix
  let elected = isJust single
  -- Keep failover within the service's liveness budget even in a cluster
  -- that normally retains registrations for a minute or longer.
  leaseTTL <- if elected then either (liftIO . fail) pure (parseSeconds 10 15 (show (min 15 (secondsValue clusterTTL)))) else pure clusterTTL
  let mode = Readiness.identify (healthChecked registration)
      -- A runtime decides how many attachments register at once. Ordinary
      -- workloads do not wait for them.
      admitted act
        | isJust (A.slot name) = withEffToIO (ConcUnlift Persistent Unlimited) $ \run -> Common.withSlot starting (run . act)
        | otherwise = act (pure ())
  usable <- newTVarIO Nothing
  liftIO (removeIfExists (markerOf name) >> createDirectoryIfMissing True (stateOf name))
  let identity ident = Attempt prefix service ident key
  markUnselected name identity
  admitted $ \registered -> withEtcd (E.withMeshEtcd server) $ do
    initial <- readTVarIO published
    value <- payload registration initial
    -- Reclaiming a live instance after an outage must not withdraw it
    -- from DNS between the claim and its first readiness report. Only the
    -- namespace that already has this address may report with the claim.
    let selected attempt = do
          checkSelection inventoryNow name registration (declaredPeers initial)
          status <- Netd.readStatus name
          let addressed s = Netd.publicKey s == key && Netd.addressed s == Just (service, instanceId attempt)
          if not elected && any addressed status
            then Just . fst <$> Readiness.localReport query mode name key
            else pure Nothing
    -- Named claims compare the service prefix for compatibility with
    -- live registrars. Keep local contenders from invalidating that same
    -- comparison and repeatedly allocating leases during a burst.
    let claiming = exclusive name (claim nameIndex registrationProof leaseTTL (journalOf name) (idFileOf name) elected label identity value selected)
    owned <-
      if isJust label && not elected
        then exclusive (T.unpack (Peer.servicePrefix prefix service)) claiming
        else claiming
    liftIO registered
    forM_ owned $ \Claim {claimed, lease, written} -> do
      -- Only the current registration can initialize the shared value.
      -- No lease: even a complete outage must not elect another founder.
      forM_ initialKey $ \k -> do
        let target = Peer.sharedKey prefix service k
        void (transaction [E.Modified (registrationKey claimed) written, E.Missing target] [E.Put target (BL.toStrict (encode label)) Nothing])
      epoch <- liftIO bootMicros
      let fence = Netd.Fence ns prefix service key epoch
          -- Deadlines come only from acknowledgments of this registration's
          -- own keepalive. A successful read is not a lease renewal.
          pulse deadline = do
            now <- liftIO bootMicros
            until' <- liftIO deadline
            -- A stalled netd must not keep the election while the kernel
            -- has already fenced it. Stop renewing if it cannot confirm
            -- a refresh within the lifetime of the previous permit.
            liftIO $ Netd.requestWithin 5 (fence (Just (min (now + 6000000) (until' - 1500000))))
          keep = keepAlive lease $ \deadline -> do
            if elected then pulse deadline else liftIO (Netd.request (Netd.Address ns (instanceId claimed)))
            liftIO $ do
              atomicWrite (markerOf name) (encodeState registeredVersion (instanceId claimed))
            -- Keep renewing this lease even if retiring an old instance needs
            -- a new connection.
            let running =
                  concurrently_ (Readiness.observe query records name claimed lease mode usable) $
                    concurrently_
                      (republish registration published claimed lease written initial)
                      ( concurrently_ (retireOthers name claimed) $ case A.slot name of
                          Just _ -> pure ()
                          Nothing -> campaign (fst <$> registrationProof) ns prefix service claimed lease leaseTTL (Readiness.permitsLease claimed usable)
                      )
            if elected then concurrently_ (forever (threadDelay 1000000 >> pulse deadline)) running else running
          -- Netd acknowledges only after closing the packet gates and
          -- confirming that the member units have stopped. Otherwise the
          -- etcd lease expires naturally.
          yield = do
            cleared <- liftIO (Common.trySync (Netd.requestWithin 5 (fence Nothing)))
            -- Cancellation of the campaign can abandon the registration
            -- connection. Revoke only on a fresh connection to the same cluster.
            when (isRight cleared) $ do
              revoked <- trySync (race (threadDelay 3000000) (sameCluster (revoke lease)))
              case revoked of
                Left err -> logFailure (name ++ ": releasing singleton lease") err
                Right (Left ()) -> logLine (name ++ ": singleton lease release timed out")
                Right (Right ()) -> pure ()
            liftIO (removeIfExists (markerOf name))
      if elected then keep `finally` yield else keep
  where
    name = NS.serviceName ns
    Registration prefix service key single _ label initialKey = registration

-- Marks the saved instance ID's intent for retirement if its service is no
-- longer selected.
markUnselected :: (Registering es) => String -> (Peer.InstanceId -> Attempt) -> Eff es ()
markUnselected name identity = do
  inventoryNow <- asks inventoryOf
  saved <- liftIO (savedInstanceId (idFileOf name))
  forM_ saved $ \ident -> exclusive name . liftIO $ do
    let file = attemptFile (journalOf name) (identity ident)
    intent <- readIntent file
    forM_ intent $ \i -> do
      inventory <- inventoryNow
      when (unselected inventory name i) (markRetiring file)

-- The registration value.
payload :: (Reader Registrar :> es, IOE :> es) => Registration -> Published -> Eff es ByteString
payload registration p = do
  health <- asks healthPort
  when (port p == health) $ liftIO (fail "Mesh health and WireGuard ports must differ")
  pure . BL.toStrict . encode $
    object $
      [ "publicKey" .= workloadKey registration,
        "instanceName" .= instanceName registration,
        "publicAddresses" .= addresses p,
        "peers" .= adverts p,
        "port" .= port p,
        "healthPort" .= health,
        "reports" .= reports p,
        "weight" .= weight p,
        "healthChecked" .= True,
        "restartReservations" .= True
      ]
        ++ ["transport" .= t | Just t <- [transport p]]

-- The workload still runs this service, with these peers, in this mesh.
checkSelection :: IO Inventory.Inventory -> String -> Registration -> Set Peer.ServiceId -> IO ()
checkSelection inventoryNow name (Registration prefix service _ single checked label initialKey) peers = do
  current <- readJson (Inventory.settingsFile name)
  inventory <- inventoryNow
  selected <- maybe (pure Nothing) (Inventory.activeService name) (Inventory.lookupService name inventory)
  let sameScope = selectedScope name inventory == Just (prefix, service)
      sameDeclarations =
        Peer.settingsId current == service
          && Map.keysSet (Peer.settingsPeers current) == peers
      sameMode = case selected of
        Just entry ->
          Inventory.singleton entry == single
            && Inventory.healthChecked entry == checked
            && Inventory.initialInstance entry == initialKey
            && Inventory.instanceName entry == label
        Nothing -> False
  unless (sameScope && sameDeclarations && sameMode) $
    fail "Mesh service declarations changed during registration"

-- Republishes a changed value, only over the registration this agent wrote.
republish ::
  (Registering es, Etcd :> es) =>
  Registration ->
  TVar Published ->
  Attempt ->
  E.Lease ->
  E.Revision ->
  Published ->
  Eff es a
republish registration published claimed lease = loop
  where
    slot = registrationKey claimed
    loop written current = do
      next <- atomically (readTVar published >>= \p -> if p == current then retry else pure p)
      value <- payload registration next
      -- Lease renewal uses a different socket. The original connection
      -- can have timed out during a long interval between changes.
      rewritten <- sameCluster $ transaction [E.Modified slot written] [E.Put slot value (Just (E.leaseId lease))]
      case rewritten of
        Just revision -> loop revision next
        Nothing -> liftIO (fail "Mesh registration changed outside this agent")

-- Retires the workload's other journaled identities in this mesh, for example
-- its key from before a reboot. The retirement pass retires those in other
-- meshes through their own etcd clusters.
retireOthers :: (Registering es, Etcd :> es) => String -> Attempt -> Eff es ()
retireOthers name active =
  cleanupQueue (journalOf name) active $ \file -> exclusive name $ do
    intent <- liftIO (readIntent file)
    let other i = claimIdentity i /= active && meshPrefix (claimIdentity i) == meshPrefix active
    forM_ intent $ \i -> when (other i) $ do
      liftIO (markRetiring file)
      publishPending sameCluster file i

selectedScope :: String -> Inventory.Inventory -> Maybe (Peer.MeshPrefix, Peer.ServiceId)
selectedScope name inventory = do
  service <- Inventory.lookupService name inventory
  pure (Inventory.ipv6Prefix service, Inventory.id service)

-- A registration ends when its workload no longer runs that service in that mesh.
unselected :: Inventory.Inventory -> String -> Intent -> Bool
unselected inventory name i =
  selectedScope name inventory /= Just (meshPrefix (claimIdentity i), serviceId (claimIdentity i))

-- netd deletes a workload's key when the workload goes down, so a registration
-- of any key other than the one netd publishes can never carry traffic again.
-- A restart that keeps the namespace keeps the key. A status file netd has
-- not rewritten for this release yet says nothing about the key.
stale :: Bool -> Maybe Netd.Status -> Intent -> Bool
stale present status i = case status of
  Just s -> Netd.publicKey s /= publicKey (claimIdentity i)
  Nothing -> not present

-- Retire registrations whose workload no longer runs that service in this
-- mesh or is down, and finish the retirements that are already pending.
-- Peers then drop a stopped instance at once instead of keeping it as absent.
-- Workloads are independent, so one held up by a long registration doesn't
-- delay the rest. Every retirement is attempted before the failures are
-- reported, so an old, inaccessible etcd prefix cannot starve the currently
-- selected scope.
retire :: (Registering es) => Maybe [String] -> Eff es ()
retire selected = do
  names <- maybe (liftIO (listIfPresent stateRoot)) pure selected
  failures <- withEffToIO (ConcUnlift Persistent Unlimited) $ \run ->
    concat <$> pooledForConcurrentlyN 8 names (run . retireWorkload)
  unless (null failures) $ liftIO (fail (unlines failures))

retireWorkload :: (Registering es) => String -> Eff es [String]
retireWorkload name = do
  listed <- trySync (liftIO (registrationFiles (journalOf name)))
  case listed of
    Left err -> pure [name ++ ": " ++ describe err]
    Right files -> do
      outcomes <- forM files $ \file -> (file,) <$> trySync (exclusive name (retireFile file))
      when (isJust (A.slot name)) $ exclusive name . liftIO $ do
        present <- doesFileExist (Netd.statusFile name)
        remaining <- registrationFiles (journalOf name)
        unless (present || not (null remaining)) (removePathForcibly (stateOf name))
      pure [file ++ ": " ++ describe err | (file, Left err) <- outcomes]
  where
    -- The inventory and status are read under the lock, so a registration
    -- that just claimed the slot again is not retired.
    retireFile file = do
      inventory <- asks inventoryOf >>= liftIO
      present <- liftIO (doesFileExist (Netd.statusFile name))
      status <- liftIO (Netd.readStatus name)
      intent <- liftIO (readIntent file)
      forM_ intent $ \i -> do
        when (unselected inventory name i || stale present status i) (liftIO (markRetiring file))
        found <- asks (Map.lookup (meshPrefix (claimIdentity i)) . clusters)
        case found of
          Just cluster -> publishPending (withEtcd (E.withMeshEtcd (server cluster))) file i
          -- Without its etcd cluster, the registration expires with its lease.
          Nothing -> do
            retiring <- liftIO (retirementPending file)
            when retiring $ do
              logLine ("Retiring " ++ file ++ " without a marker: its etcd cluster is no longer configured")
              liftIO (completeRetirement file)

-- Holds the workload's leases. Each is a key of its service that one
-- registration at a time owns, on the registration's etcd lease, so it goes
-- with the registration. Every two seconds the agent takes those that are
-- free and tells netd which the workload holds: until half the lease's time
-- after the check began, so that a holder cut off from etcd stops counting on
-- a lease before another instance can take it. When registration ends, the
-- workload holds none, and its keys go. A key that the workload's previous
-- registration took, on an etcd lease that outlives it, passes to the new
-- registration. The key of a lease that the service no longer declares goes
-- once netd has removed its file. An etcd error ends the registration, as
-- elsewhere, so that the next one connects again; a failed read of the
-- inventory or report to netd is retried, and meanwhile the workload stops
-- holding its leases at the time last reported.
campaign ::
  (Registering es, Etcd :> es) =>
  Maybe Text ->
  NS.Workload ->
  Peer.MeshPrefix ->
  Peer.ServiceId ->
  Attempt ->
  E.Lease ->
  Seconds ->
  Eff es Bool ->
  Eff es a
campaign protected ns prefix service claimed lease ttl canHold =
  go [] `finally` release
  where
    name = NS.serviceName ns
    ours = BL.toStrict (encode (object ["instance" .= instanceId claimed]))
    keyOf = Peer.leaseKey prefix service
    report leases = Netd.request (Netd.Leases ns prefix service leases)
    go previous = do
      current <- check previous
      threadDelay 2000000
      go current
    eligible entry key = case Map.lookup key (Inventory.leaseChecks entry) of
      Nothing -> pure True
      Just [] -> pure False
      Just (program : args) -> do
        result <- trySync (liftIO (readProcessBytes CloseStderr program args))
        case result of
          Left err -> False <$ logFailure (name ++ ": checking lease " ++ T.unpack key) err
          Right (status, _) -> pure (status == ExitSuccess)
    -- Returns the names to look after next time: those eligible, and those
    -- withdrawn whose keys may still be held.
    check previous = do
      loaded <- trySync (asks inventoryOf >>= liftIO)
      case loaded of
        Left err -> previous <$ logFailure (name ++ ": reading the inventory") err
        Right inventory -> do
          -- Only while the workload is still this service: a deployment can
          -- give its name to another.
          names <- case Map.lookup name (Inventory.services inventory) of
            Just entry
              | (Inventory.ipv6Prefix entry, Inventory.id entry) == (prefix, service),
                not (null (Inventory.leases entry)) -> do
                  available <- canHold
                  if available then filterM (eligible entry) (Inventory.leases entry) else pure []
            _ -> pure []
          let withdrawn = filter (`notElem` names) previous
          if null names && null withdrawn
            then pure []
            else do
              started <- liftIO getPOSIXTime
              (_, entries) <- readSnapshot (traverse (E.point . keyOf) (names ++ withdrawn))
              let (current, old) = splitAt (length names) entries
              held <- forM (zip names current) $ \(leaseName, entry) -> (leaseName,) <$> acquire (keyOf leaseName) entry
              let expiry = floor started + toInteger (secondsValue ttl) `div` 2
              reported <- trySync (liftIO (report [Netd.Lease leaseName isHeld expiry | (leaseName, isHeld) <- held]))
              case reported of
                Left err -> (names ++ withdrawn) <$ logFailure (name ++ ": reporting leases") err
                Right () -> do
                  forM_ (zip withdrawn old) $ \(leaseName, entry) -> case entry of
                    Just e
                      | E.entryValue e == ours && E.entryLease e == Just (E.leaseId lease) ->
                          void (transaction [E.Modified (keyOf leaseName) (E.entryRevision e)] [E.Delete (keyOf leaseName)])
                    _ -> pure ()
                  pure names
    acquire key entry = case entry of
      Nothing -> took (E.Missing key)
      Just e
        | E.entryValue e /= ours -> pure False
        | E.entryLease e == Just (E.leaseId lease) -> pure True
        | otherwise -> took (E.Modified key (E.entryRevision e))
      where
        took condition = isJust <$> transaction (condition : [E.Missing (root <> "fence") | Just root <- [protected]]) [E.Put key ours (Just (E.leaseId lease))]
    -- Briefly, so as not to hold up the agent: the workload stops counting
    -- on its leases, and another instance can take them at once.
    release = do
      cleared <- liftIO (Common.trySync (Netd.requestWithin 5 (Netd.Leases ns prefix service [])))
      -- Without netd's word, the keys stay until the file lapses.
      when (isRight cleared) $ void (trySync (race (threadDelay 3000000) giveUp))
    giveUp = do
      (_, entries) <- readSnapshot (E.prefix (keyOf ""))
      forM_ [e | e <- entries, E.entryValue e == ours, E.entryLease e == Just (E.leaseId lease)] $ \e ->
        transaction [E.Modified (E.entryKey e) (E.entryRevision e)] [E.Delete (E.entryKey e)]
