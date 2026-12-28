{-# LANGUAGE DataKinds #-}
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
import Effectful.Concurrent.STM (atomically, newTVarIO, readTVarIO, registerDelay)
import Effectful.Exception (bracket, trySync)
import Effectful.Reader.Static (Reader, ask, asks, runReader)
import IDR.Mesh.Access qualified as Access
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Common
  ( atomicWrite,
    decodeJson,
    encodeState,
    listIfPresent,
    optionalFile,
    readSaved,
    removeIfExists,
  )
import IDR.Mesh.Converge (Scope (..), Shared (..), converge, snapshotDirectory)
import IDR.Mesh.Effects
import IDR.Mesh.Health qualified as Health
import IDR.Mesh.Identity (ServiceId, serviceIdText)
import IDR.Mesh.Instance qualified as Instance
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Probe (saveUnhealthy, savedUnhealthy)
import IDR.Mesh.Transport (Transport)
import IDR.Mesh.Transport qualified as Transport
import IDR.Mesh.UnitState (withUnitQueries)
import IDR.Underlay.Client qualified as Underlay
import IDR.Underlay.Protocol qualified as Underlay
import System.Directory (createDirectory, removePathForcibly)
import System.FilePath (dropExtension, takeExtension, (</>))
import System.INotify (EventVariety (Delete, MoveIn), addWatch, initINotify, killINotify)
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP)
import System.Timeout (timeout)

-- The health port, the file that lists the etcd clusters, and the addresses to
-- advertise instead of discovered ones.
data Config = Config
  { healthPort :: Int,
    clustersFile :: FilePath,
    explicitAddresses :: [IP],
    -- Where idr-connectivity writes this machine's transport, if it runs.
    transportFile :: Maybe FilePath
  }

data Signals = Signals
  { -- Bumped by every event that can change which workloads should run.
    changes :: TVar Int,
    -- Set when a retirement pass is due.
    retiring :: TVar Bool
  }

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
  registrar <- Instance.Registrar (healthPort config) query inventoryNow <$> Instance.readClusters (clustersFile config)
  signals <- Signals <$> STM.newTVarIO 0 <*> STM.newTVarIO True
  reloads <- STM.newTVarIO 0
  -- Only a deployment can change access. Workload status events also
  -- wake the inventory supervisor, without touching the publisher.
  let reload = STM.atomically $ do
        modifyTVar' (changes signals) (+ 1)
        modifyTVar' reloads (+ 1)
  void $ installHandler sigHUP (Catch reload) Nothing
  -- Registrations of the previous run end with it.
  removePathForcibly Instance.registeredDirectory
  createDirectory Instance.registeredDirectory
  shared <-
    Shared
      <$> STM.newTVarIO Nothing
      <*> STM.newTVarIO 0
      <*> (savedUnhealthy >>= STM.newTVarIO)
      <*> STM.newTVarIO Map.empty
      <*> (maybe (pure Nothing) (const Transport.saved) (transportFile config) >>= STM.newTVarIO)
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
          retireLoop
        ]
          ++ [followTransport file | Just file <- [transportFile config]]
      )

wake :: Signals -> IO ()
wake signals = STM.atomically (modifyTVar' (changes signals) (+ 1))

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
  -- netd replaces status files by rename and deletes them on Down. A queue
  -- overflow also arrives as an event.
  let statuses = BS.pack Netd.statusDirectory
  void . liftIO $ addWatch inotify [MoveIn, Delete] statuses (const (wake signals))
  loop (Map.empty, Map.empty) Nothing
  where
    loop running seen = do
      host <- ask >>= atomically . reachable
      before <- asks changes >>= readTVarIO
      outcome <- trySync (reconcileWorkloads host running seen)
      next <- case outcome of
        Right next -> pure next
        Left err -> (running, seen) <$ logFailure "Could not reconcile mesh workloads" err
      waitForChange host before
      uncurry loop next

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

-- What retirement depends on: the inventory and which workloads are up.
type Observed = (Maybe BS.ByteString, Set.Set String)

-- Matches the workers to the inventory and the up workloads, and schedules a
-- retirement pass when either changed.
reconcileWorkloads ::
  (Agent es) =>
  Reachable ->
  Running ->
  Maybe Observed ->
  Eff es (Running, Maybe Observed)
reconcileWorkloads host@(advertised, _) (registrations, controllers) seen = do
  -- The inventory is a symlink into the current system generation.
  inventory <- liftIO (optionalFile (BS.readFile Inventory.inventoryFile))
  let services = fmap Inventory.services . decodeJson Inventory.inventoryFile
  selected <- liftIO (maybe (pure Map.empty) services inventory)
  up <- liftIO Netd.upWorkloads
  active <-
    liftIO $
      Map.traverseWithKey
        ( \name (ns, service, status) -> do
            resolved <- Inventory.resolveName name service
            pure (ns, resolved, status)
        )
        (wanted selected up)
  let named (_, service, _) = not (Inventory.generated service) || Inventory.instanceName service /= Nothing
      workloads = maybe Map.empty (const (Map.filter named active)) advertised
  registrations' <-
    reconcile registrations (registrationOf host <$> workloads) (start Instance.register) feed
  controllers' <- reconcile controllers (scopeOf <$> workloads) (start converge) feed
  -- Without an inventory every snapshot stays. The workers already run, so a
  -- failure here must not undo this pass.
  forM_ inventory $ \_ -> do
    swept <- trySync (liftIO (removeStale snapshotDirectory selected))
    either (logFailure "Could not remove retained peer snapshots") pure swept
    -- idr-connectivity keeps the paths of the workloads that are up.
    withdrawn <- trySync (liftIO (removeStale Transport.exportDirectory active))
    either (logFailure "Could not remove the machine transports of stopped workloads") pure withdrawn
  -- Retire after a removed or stopped registration has ended.
  let observed = (inventory, Set.fromList (map (NS.serviceName . fst) up))
  when (seen /= Just observed) $ asks retiring >>= \due -> atomically (writeTVar due True)
  pure ((registrations', controllers'), Just observed)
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

-- Waits until what registrations say of the host or the change counter differ
-- from what the last pass saw, or for five minutes.
waitForChange :: (Agent es) => Reachable -> Int -> Eff es ()
waitForChange host before = do
  shared <- ask
  counter <- asks changes
  let changed =
        (reachable shared >>= check . (/= host))
          `orElse` (readTVar counter >>= check . (/= before))
  liftIO (void (timeout 300000000 (STM.atomically changed)))

-- The up workloads whose service is in the inventory.
wanted ::
  Map String Inventory.Service ->
  [(NS.Workload, Netd.Status)] ->
  Map String (NS.Workload, Inventory.Service, Netd.Status)
wanted selected up =
  Map.fromList
    [ (name, (ns, service, status))
    | (ns, status) <- up,
      let name = NS.serviceName ns,
      Just service <- [Map.lookup name selected]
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
  liftIO (wake signals)

-- Retirement -----------------------------------------------------------------

-- Retires removed registrations and prunes their key stores whenever the
-- inventory or the set of up workloads changes, retrying while it fails.
retireLoop :: (Agent es) => Eff es a
retireLoop = forever $ do
  due <- asks retiring
  atomically (readTVar due >>= check >> writeTVar due False)
  -- Pruning is local, so it does not wait for etcd.
  (retired, pruned) <-
    concurrently (trySync Instance.retire) (trySync (liftIO (Netd.request Netd.Prune)))
  let results = [retired, pruned]
  unless (null (lefts results)) $ do
    mapM_ (logFailure "Could not retire mesh instances") (lefts results)
    threadDelay 5000000
    atomically (writeTVar due True)
