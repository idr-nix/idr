{-# LANGUAGE DataKinds #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The unprivileged host agent. It registers every up workload, discovers its
-- peers and retires removed workloads. It holds the etcd credentials, and asks
-- netd for the privileged work.
module IDR.Mesh.Agent (Config (..), run) where

import Control.Concurrent.STM (TVar, check, modifyTVar', orElse, readTVar, writeTVar)
import Control.Concurrent.STM qualified as STM
import Control.Monad (forM_, forever, unless, void, when)
import Data.ByteString.Char8 qualified as BS
import Data.Either (lefts)
import Data.IP (IP)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Effectful
import Effectful.Concurrent (Concurrent, runConcurrent, threadDelay)
import Effectful.Concurrent.Async
  ( Async,
    async,
    cancel,
    concurrently,
    mapConcurrently_,
    poll,
    withAsync,
  )
import Effectful.Concurrent.STM (atomically, newTVarIO, registerDelay)
import Effectful.Exception (bracket, trySync)
import Effectful.Reader.Static (Reader, ask, asks, runReader)
import IDR.Mesh.Access qualified as Access
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common
  ( atomicWrite,
    encodeState,
    listIfPresent,
    readSaved,
    removeIfExists,
  )
import IDR.Mesh.Common qualified as Common
import IDR.Mesh.Converge (Scope (..), Shared (..), converge, snapshotDirectory)
import IDR.Mesh.Effects
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Usage (usageFile, usageVersion)
import IDR.Mesh.Health qualified as Health
import IDR.Mesh.Identity (ServiceId, meshPrefixText, serviceIdText)
import IDR.Mesh.Instance qualified as Instance
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Peers (newPool)
import IDR.Mesh.Probe (saveUnhealthy, savedUnhealthy)
import IDR.Mesh.Transport (Transport)
import IDR.Mesh.Transport qualified as Transport
import IDR.Mesh.UnitState (withUnitQueries)
import IDR.Underlay.Client qualified as Underlay
import IDR.Underlay.Protocol qualified as Underlay
import System.Directory (createDirectoryIfMissing, listDirectory, removeFile)
import System.FilePath (dropExtension, takeExtension, (</>))
import System.INotify (Event (Deleted, MovedIn), EventVariety (Delete, MoveIn), addWatch, initINotify, killINotify)
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP)

-- The health port, the file that lists the etcd clusters, and the addresses to
-- advertise instead of discovered ones.
data Config = Config
  { healthPort :: Int,
    clustersFile :: FilePath,
    explicitAddresses :: [IP],
    -- Where idr-connectivity writes this machine's transport, if it runs.
    transportFile :: Maybe FilePath
  }

-- A lost notification requests a complete pass. A set coalesces all
-- ordinary changes to a workload until its next observation.
data Scan = All | Only (Set.Set String) deriving (Eq)

data Signals = Signals {changes :: TVar Scan, retiring :: TVar Scan, records :: A.Changes}

schedule :: TVar Scan -> Scan -> STM.STM ()
schedule queue request = modifyTVar' queue $ \prior -> case (prior, request) of
  (Only a, Only b) -> Only (Set.union a b)
  _ -> All

takeScan :: TVar Scan -> STM.STM Scan
takeScan queue = do
  pending <- readTVar queue
  check (pending /= Only Set.empty)
  writeTVar queue (Only Set.empty)
  pure pending

type Agent es =
  ( Reader Instance.Registrar :> es,
    Reader Shared :> es,
    Reader Signals :> es,
    Locks :> es,
    Log :> es,
    Concurrent :> es,
    IOE :> es
  )

run :: Config -> IO ()
run config = withUnitQueries $ \query -> do
  inventoryNow <- Inventory.cachedReader
  attached <- A.newChanges
  registrar <- Instance.Registrar (healthPort config) query inventoryNow attached <$> Instance.readClusters (clustersFile config)
  signals <- Signals <$> STM.newTVarIO All <*> STM.newTVarIO (Only Set.empty) <*> pure attached
  reloads <- STM.newTVarIO 0
  -- Only a deployment can change access. Workload status events also
  -- wake the inventory supervisor, without touching the publisher.
  let reload = wake signals >> STM.atomically (modifyTVar' reloads (+ 1))
  void $ installHandler sigHUP (Catch reload) Nothing
  -- Registrations of the previous run end with it. Other programs watch
  -- the directory, so keep it.
  createDirectoryIfMissing False Instance.registeredDirectory
  listDirectory Instance.registeredDirectory >>= mapM_ (removeFile . (Instance.registeredDirectory </>))
  shared <-
    Shared
      <$> STM.newTVarIO Nothing
      <*> STM.newTVarIO 0
      <*> (savedUnhealthy >>= STM.newTVarIO)
      <*> STM.newTVarIO Map.empty
      <*> (maybe (pure Nothing) (const Transport.saved) (transportFile config) >>= STM.newTVarIO)
      <*> newPool
  let effects =
        runEff
          . runConcurrent
          . runLog
          . runLocks
          . runReader registrar
          . runReader shared
          . runReader signals
  effects $
    mapConcurrently_
      id
      ( [ followUnderlay (explicitAddresses config),
          liftIO (Access.follow reloads (Instance.server <$> Instance.clusters registrar)),
          supervise,
          forever (threadDelay 300000000 >> liftIO (wake signals)),
          retireLoop,
          recordUsage
        ]
          ++ [followTransport file | Just file <- [transportFile config]]
      )

wake :: Signals -> IO ()
wake signals = STM.atomically (schedule (changes signals) All >> A.changed (records signals) Nothing)

-- Physical network -----------------------------------------------------------

-- The agent can run in a network namespace of its own: the underlay service
-- observes the host's addresses and probes the peers' endpoints for it.
followUnderlay :: (Agent es) => [IP] -> Eff es a
followUnderlay explicit = do
  shared <- ask
  -- A snapshot that no longer parses only means the first one counts as a
  -- change.
  saved <- liftIO (readSaved Addresses.addressesVersion Addresses.addressesFile)
  previous <- newTVarIO saved
  let request =
        Underlay.Request (TE.decodeUtf8 Health.probe) . concat . Map.elems
          <$> readTVar (targets shared)
          <*> readTVar (unhealthy shared)
      fallback = do
        threadDelay 5000000
        atomically $ do
          known <- readTVar (addresses shared)
          when (isNothing known) $
            writeTVar (addresses shared) (Addresses.advertised . Addresses.advertise explicit <$> saved)
  -- The workloads do not wait for a service that is down when the addresses
  -- are known from an earlier run.
  withAsync fallback $ \_ -> liftIO . Underlay.follow request $ \state -> do
    before <- STM.readTVarIO previous
    let snapshot = Addresses.advertise explicit (Underlay.addresses state)
        failing = Underlay.failing state
    unless (before == Just snapshot) $
      atomicWrite Addresses.addressesFile (encodeState Addresses.addressesVersion snapshot)
    healthChanged <- STM.atomically $ do
      writeTVar previous (Just snapshot)
      writeTVar (addresses shared) (Just (Addresses.advertised snapshot))
      when (Addresses.transportChanged before snapshot) $ modifyTVar' (transport shared) (+ 1)
      known <- readTVar (unhealthy shared)
      when (known /= failing) $ writeTVar (unhealthy shared) failing
      pure (known /= failing)
    when healthChanged $ saveUnhealthy failing

followTransport :: (Agent es) => FilePath -> Eff es ()
followTransport file = do
  known <- asks machine
  latest <- liftIO (STM.newTVarIO Nothing)
  mapConcurrently_
    id
    [ publishTransport known latest,
      liftIO (Transport.follow file (STM.atomically . writeTVar latest . Just))
    ]

-- Each workload's registration carries the advert, so that a change costs one
-- write to etcd per workload. A machine that changes networks rewrites its
-- advert several times in a row. Wait until it stays the same for two seconds,
-- at most ten, and leave ten seconds between changes. Without any known advert
-- the first one is taken at once.
publishTransport :: (Agent es) => TVar (Maybe Transport) -> TVar (Maybe Transport) -> Eff es a
publishTransport known latest = forever $ do
  (first, before) <- atomically $ do
    current <- readTVar known
    found <- readTVar latest
    check (isJust found && found /= current)
    pure (isNothing current, found)
  unless first $ registerDelay 10000000 >>= settle before
  found <- atomically $ do
    found <- readTVar latest
    writeTVar known found
    pure found
  saved <- trySync (liftIO (mapM_ Transport.save found))
  either (logFailure "Could not save the machine transport") pure saved
  threadDelay 10000000
  where
    settle before deadline = do
      still <- registerDelay 2000000
      next <- atomically $ do
        found <- readTVar latest
        late <- readTVar deadline
        quiet <- readTVar still
        check (found /= before || late || quiet)
        pure (if late || found == before then Nothing else Just found)
      mapM_ (`settle` deadline) next

-- Discovery ------------------------------------------------------------------

-- Writes what the agent asked of each etcd cluster, for the metrics, at most
-- every five seconds and only after it asked for more.
recordUsage :: (Agent es) => Eff es ()
recordUsage = do
  meters <- asks (Map.mapKeys meshPrefixText . Map.map (E.usage . Instance.server) . Instance.clusters)
  let loop written = do
        used <- atomically $ do
          latest <- sequenceA meters
          latest <$ check (Just latest /= written)
        outcome <- trySync (liftIO (atomicWrite usageFile (encodeState usageVersion used)))
        either (logFailure "Could not record the use of etcd") pure outcome
        threadDelay 5000000
        loop (either (const written) (const (Just used)) outcome)
  -- Without a cluster no variable could end the wait.
  unless (Map.null meters) (loop Nothing)

-- Workloads ------------------------------------------------------------------

-- A thread per workload: what it follows, how to feed it, and the thread.
data Worker k a = Worker k a (Async ())

type Workers k a = Map String (Worker k a)

-- One registration and one convergence per up workload in the inventory. Both
-- wait for the first address sample. Reconcile when netd changes a workload's
-- status, when the inventory changes, when the host's public addresses or
-- transport change, and every five minutes in case an event was missed.
supervise :: (Agent es) => Eff es a
supervise = bracket (liftIO initINotify) (liftIO . killINotify) $ \inotify -> do
  signals <- ask
  let notify path = do
        let file = BS.unpack path
        when (takeExtension file == ".json") $
          STM.atomically (schedule (changes signals) (Only (Set.singleton (dropExtension file))))
      record path = do
        let file = BS.unpack path
        when (takeExtension file == ".json") $
          forM_ (A.parseKey (dropExtension file)) (STM.atomically . A.changed (records signals) . Just)
  void . liftIO $ addWatch inotify [MoveIn, Delete] (BS.pack Netd.statusDirectory) $ \case
    MovedIn False file _ -> notify file
    Deleted False file -> notify file
    _ -> wake signals
  -- The workers read the records only after this.
  void . liftIO $ addWatch inotify [MoveIn, Delete] (BS.pack A.root) $ \case
    MovedIn False file _ -> record file
    Deleted False file -> record file
    _ -> wake signals
  loop (Map.empty, Map.empty) (Nothing, Nothing)
  where
    loop running previous = do
      shared <- ask
      queue <- asks changes
      let different = reachable shared >>= check . (/= previous)
      atomically (different `orElse` (readTVar queue >>= check . (/= Only Set.empty)))
      threadDelay 30000
      (host, scan) <- atomically $ do
        current <- reachable shared
        if current /= previous
          then writeTVar queue (Only Set.empty) >> pure (current, All)
          else (current,) <$> takeScan queue
      outcome <- trySync (reconcileWorkloads host running scan)
      case outcome of
        Right next -> loop next host
        Left err -> do
          logFailure "Could not reconcile mesh workloads" err
          threadDelay 1000000
          atomically (schedule queue scan)
          loop running previous

-- What registrations say of the host: the advertised addresses, once known, and
-- the machine's transport.
type Reachable = (Maybe [Text], Maybe Transport)

reachable :: Shared -> STM.STM Reachable
reachable shared = (,) <$> readTVar (addresses shared) <*> readTVar (machine shared)

-- The registration and convergence workers of every wanted workload.
type Running =
  ( Workers Instance.Registration (TVar Instance.Published),
    Workers Scope (TVar (Maybe Integer))
  )

reconcileWorkloads :: (Agent es) => Reachable -> Running -> Scan -> Eff es Running
reconcileWorkloads host@(advertised, _) (registrations, controllers) scan = do
  selected <- asks Instance.inventoryOf >>= liftIO
  let upOne name = do
        ns <- either fail pure (NS.parseService name)
        fmap (ns,) <$> Netd.readStatus name
  up <- liftIO $ case scan of
    All -> Netd.upWorkloads
    Only names -> foldMap (maybe [] pure) <$> traverse upOne (Set.toList names)
  active <-
    liftIO . fmap (Map.mapMaybe id) $
      Map.traverseWithKey
        ( \name (ns, service, status) -> do
            -- One that cannot be resolved must not hold up the others.
            resolved <- Common.trySync (Inventory.activeService name service)
            either (Common.logLine . ((name ++ ": ") ++) . Common.describe) (const (pure ())) resolved
            pure (either (const Nothing) (fmap (\entry -> (ns, entry, status))) resolved)
        )
        (wanted selected up)
  let named (_, service, _) = not (Inventory.generated service) || Inventory.instanceName service /= Nothing
      workloads = maybe Map.empty (const (Map.filter named active)) advertised
      split running = case scan of
        All -> (running, Map.empty)
        Only names -> (Map.restrictKeys running names, Map.withoutKeys running names)
      (rs, otherRegs) = split registrations
      (cs, otherScopes) = split controllers
  registrations' <- reconcile rs (registrationOf host <$> workloads) (start Instance.register) feed
  controllers' <- reconcile cs (scopeOf <$> workloads) (start converge) feed
  -- Retire only after a stopped registration has ended. Do not turn a
  -- failed cache cleanup into a second set of workers.
  due <- asks retiring
  let stopped = Map.keysSet (Map.difference rs registrations')
      keep = Map.union (Inventory.services selected) (Map.map (\(_, service, _) -> service) active)
  swept <- trySync $ case scan of
    All -> do
      atomically (schedule due All)
      liftIO (removeStale snapshotDirectory keep)
      -- idr-connectivity keeps the paths of the workloads that are up.
      liftIO (removeStale Transport.exportDirectory active)
    Only names -> do
      let gone = Set.filter (isJust . A.slot) (names `Set.difference` Map.keysSet keep)
      atomically (schedule due (Only (Set.union stopped gone)))
      forM_ (Set.toList gone) $ \name ->
        liftIO (removeIfExists (snapshotDirectory </> name ++ ".json"))
      forM_ (Set.toList (names `Set.difference` Map.keysSet active)) $ \name ->
        liftIO (removeIfExists (Transport.exportFile name))
  either (logFailure "Could not remove retained peer snapshots or machine transports") pure swept
  pure (Map.union registrations' otherRegs, Map.union controllers' otherScopes)
  where
    -- A worker follows its value through a variable, so a changed value
    -- updates it in place.
    start work ns k value = do
      current <- newTVarIO value
      pure (current, work ns k current)
    feed current value =
      atomically (readTVar current >>= \old -> when (old /= value) (writeTVar current value))

-- Removes the snapshots in the directory of all other workloads.
removeStale :: FilePath -> Map String a -> IO ()
removeStale directory selected = do
  cached <- listIfPresent directory
  let snapshot file = takeExtension file == ".json"
      stale = [f | f <- cached, snapshot f, Map.notMember (dropExtension f) selected]
  mapM_ (removeIfExists . (directory </>)) stale

-- The up workloads whose service is in the inventory.
wanted ::
  Inventory.Inventory ->
  [(NS.Workload, Netd.Status)] ->
  Map String (NS.Workload, Inventory.Service, Netd.Status)
wanted selected up =
  Map.fromList
    [ (name, (ns, service, status))
    | (ns, status) <- up,
      let name = NS.serviceName ns,
      Just service <- [Inventory.lookupService name selected]
    ]

registrationOf ::
  Reachable ->
  (NS.Workload, Inventory.Service, Netd.Status) ->
  (NS.Workload, Instance.Registration, Instance.Published)
registrationOf (advertised, stable) (ns, service, status) =
  ( ns,
    Instance.Registration (Inventory.ipv6Prefix service) (Inventory.id service) (Netd.publicKey status) (Inventory.singleton service) (Inventory.healthChecked service) (Inventory.instanceName service) (Inventory.initialInstance service),
    Instance.Published (Netd.port status) (Inventory.peers service) grants (fromMaybe [] advertised) reports (Inventory.weight service) stable
  )
  where
    -- A value that the workload trusts but did not load at its start, as one
    -- added since, counts as relied on with none of its certificates.
    reports =
      Map.union
        (fromMaybe Map.empty (Netd.reports status))
        (Map.fromList [(serviceIdText peer <> "/" <> value, []) | (peer, values) <- Map.toList (Inventory.trust service), value <- values])
    -- netd's status can trail a declaration change, so a revoked grant is
    -- never published again.
    grants = Map.restrictKeys (Netd.adverts status) (Inventory.peers service)

scopeOf ::
  (NS.Workload, Inventory.Service, Netd.Status) ->
  (NS.Workload, Scope, Maybe Integer)
scopeOf (ns, service, status) =
  let (own, peers) = declarations service
      pairs field = [(peer, value) | (peer, values) <- Map.toList (field service), value <- values]
      scope =
        Scope
          { mesh = Inventory.ipv6Prefix service,
            own,
            declared = Set.toList peers,
            limits = Inventory.maxInstances service,
            key = Netd.publicKey status,
            listenPort = Netd.port status,
            shares = Inventory.shared service,
            trusts = pairs Inventory.trust,
            reading = pairs Inventory.reading
          }
   in (ns, scope, Netd.switchAt status)

-- The service's ID and its declared peer services.
declarations :: Inventory.Service -> (ServiceId, Set.Set ServiceId)
declarations service = (Inventory.id service, Inventory.peers service)

-- Keeps each live worker whose key still matches and feeds it the current
-- value. Cancels the rest, then starts what is missing, which also restarts a
-- worker that ended.
reconcile ::
  (Agent es, Eq k) =>
  Workers k a ->
  Map String (NS.Workload, k, v) ->
  (NS.Workload -> k -> v -> Eff es (a, Eff es ())) ->
  (a -> v -> Eff es ()) ->
  Eff es (Workers k a)
reconcile running desired start feed = do
  live <- traverse (\w@(Worker _ _ thread) -> (w,) <$> poll thread) running
  let current name (Worker k _ _, ended) =
        isNothing ended && fmap (\(_, k', _) -> k') (Map.lookup name desired) == Just k
      (kept, stopped) = Map.partitionWithKey current live
  mapM_ (\(Worker _ _ thread, _) -> cancel thread) stopped
  forM_ (Map.intersectionWith (,) kept desired) $ \((Worker _ a _, _), (_, _, v)) -> feed a v
  started <- flip traverse (Map.difference desired kept) $ \(ns, k, v) -> do
    (a, work) <- start ns k v
    Worker k a <$> async (supervised (NS.serviceName ns) work)
  pure (Map.union (fmap fst kept) started)

-- A worker that failed waits five seconds before it is started again.
-- Cancellation ends it at once.
supervised :: (Agent es) => String -> Eff es () -> Eff es ()
supervised name work = do
  result <- trySync work
  either (\err -> logFailure name err >> threadDelay 5000000) pure result
  signals <- ask
  atomically (schedule (changes signals) (Only (Set.singleton name)))

-- Retirement -----------------------------------------------------------------

-- Retires removed registrations and prunes their key stores whenever the
-- inventory or the set of up workloads changes, retrying while it fails.
retireLoop :: (Agent es) => Eff es a
retireLoop = forever $ do
  due <- asks retiring
  scan <- atomically (takeScan due)
  let (targets', prune) = case scan of
        All -> (Nothing, liftIO (Netd.request Netd.Prune))
        Only names -> (Just (Set.toList names), pure ())
  (retired, pruned) <- concurrently (trySync (Instance.retire targets')) (trySync prune)
  let results = [retired, pruned]
  unless (null (lefts results)) $ do
    mapM_ (logFailure "Could not retire mesh instances") (lefts results)
    threadDelay 5000000
    atomically (schedule due scan)
