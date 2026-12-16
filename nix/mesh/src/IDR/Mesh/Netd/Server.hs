{-# LANGUAGE DataKinds #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The privileged side of the mesh. It is the only writer of workload
-- namespaces, WireGuard links, ports and PSK key stores, and it serializes all
-- work on one workload. systemd starts it on demand through its socket, and it
-- exits once idle or stopped. It never tears anything down on exit, so a
-- restart is free.
module IDR.Mesh.Netd.Server (Config (..), serve, detachAll, prepareDns) where

import Control.Concurrent qualified as Conc
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (TVar, check, modifyTVar', orElse, readTVar, registerDelay, stateTVar)
import Control.Concurrent.STM qualified as STM
import Control.Exception qualified as E
import Control.Monad (forM_, guard, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.IP (IP)
import Data.List (partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Effectful
import Effectful.Concurrent (Concurrent, forkFinally, runConcurrent, threadDelay)
import Effectful.Concurrent.STM (atomically, readTVarIO)
import Effectful.Exception (bracket, finally, trySync)
import Effectful.Reader.Static (Reader, asks, runReader)
import GHC.Conc (threadWaitReadSTM)
import IDR.Common.Certificate (Fingerprint, fingerprintText)
import IDR.Common.Process (callChild, readChild)
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Apply qualified as Apply
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common
  ( atomicWritePrivate,
    atomicWriteWithMode,
    describe,
    durableWrite,
    encodeState,
    listIfPresent,
    optionalFile,
    readJson,
    readSaved,
    readState,
    removeIfExists,
  )
import IDR.Mesh.Common qualified as Common
import IDR.Mesh.Desired qualified as D
import IDR.Mesh.Device qualified as Device
import IDR.Mesh.Dns qualified as Dns
import IDR.Mesh.Effects
import IDR.Mesh.Firewall qualified as Firewall
import IDR.Mesh.Identity (InstanceId, InstanceName, ServiceId, meshAddress, serviceIdText, singletonInstance)
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd
import IDR.Mesh.Netd.Shared qualified as Shared
import IDR.Mesh.Netd.Trust qualified as Trust
import IDR.Mesh.Netns qualified as Netns
import IDR.Mesh.PSK qualified as PSK
import IDR.Mesh.PSK.Keys (keys)
import IDR.Mesh.PeerData (Settings (settingsId, settingsPrefix))
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Sharing (sharedDirectory)
import IDR.Mesh.Sharing qualified as Sharing
import IDR.Mesh.Singleton qualified as Singleton
import IDR.Mesh.Transport qualified as Transport
import IDR.Mesh.UnitState (shuttingDown, unitActive, unitState)
import IDR.Mesh.WireGuard qualified as WG
import IDR.Underlay.SocketActivation (requireSocket, withActivatedSockets)
import Network.Socket
  ( Family (AF_UNIX),
    Socket,
    SocketType (Stream),
    accept,
    close,
    getPeerCredential,
    recvFd,
    withFdSocket,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (createDirectoryIfMissing, doesFileExist, removePathForcibly)
import System.FilePath (dropExtension, takeExtension, (</>))
import System.Posix.Files (readSymbolicLink, setFileMode)
import System.Posix.IO (FdOption (CloseOnExec), closeFd, setFdOption)
import System.Posix.Signals (Handler (Catch), installHandler, sigTERM)
import System.Posix.Types (Fd (..))
import System.Timeout (timeout)
import UnliftIO.Async (pooledForConcurrentlyN, pooledForConcurrentlyN_)

-- The inclusive WireGuard port range.
data Config = Config {firstPort, lastPort :: Int}

data Env = Env
  { -- A deployment can change it while this process runs.
    config :: IORef Config,
    -- The systemd invocation and credentials of its main process.
    agentIdentity :: IORef (Maybe (String, Integer, Integer)),
    -- Port allocation runs one workload at a time.
    ports :: MVar (),
    occupied :: TVar (Set.Set A.Key),
    firewallLock :: MVar (),
    -- Work on attachments, whose number a runtime decides.
    attaching :: Common.Slots,
    inventoryOf :: IO Inventory.Inventory,
    -- Open connections.
    active :: TVar Int,
    -- The newest connection that sent each workload a desired state.
    newest :: TVar (Map String Integer),
    -- The newest connection that delivered each workload's shared values.
    newestDelivery :: TVar (Map String Integer),
    -- Each workload's key store contents that are not written yet, by path.
    pending :: TVar (Map String (Map FilePath ByteString)),
    selection :: IO (IP -> Maybe Transport.Selected)
  }

type Server es = (Reader Env :> es, Locks :> es, Log :> es, Concurrent :> es, IOE :> es)

serve :: Config -> IO ()
serve settings = withActivatedSockets $ \case
  [listener] -> do
    requireSocket [AF_UNIX] Stream listener
    stopped <- STM.newTVarIO False
    _ <- installHandler sigTERM (Catch (STM.atomically (STM.writeTVar stopped True))) Nothing
    withServer settings (republishUnusable >> acceptUntilIdle stopped listener 0)
  _ -> fail "idr-mesh netd requires exactly one activated socket"

withServer :: Config -> (forall es. (Server es) => Eff es a) -> IO a
withServer settings action = do
  reserved <- Set.fromList <$> A.listing
  env <- Env <$> newIORef settings <*> newIORef Nothing <*> newMVar () <*> STM.newTVarIO reserved <*> newMVar () <*> Common.newSlots <*> Inventory.cachedReader <*> STM.newTVarIO 0 <*> STM.newTVarIO Map.empty <*> STM.newTVarIO Map.empty <*> STM.newTVarIO Map.empty <*> Transport.selectedReader
  runEff . runConcurrent . runLog . runLocks . runReader env $ action

-- When the last template leaves the configuration. A deployment that also
-- removes the mesh stops netd with its socket, and systemd starts it no
-- more. The attached namespaces live on without it, so this process then
-- takes netd's place once netd has ended. At shutdown they end anyway.
detachAll :: IO ()
detachAll = do
  stopping <- shuttingDown
  unless stopping $ do
    result <- Common.trySync (requestWithin 900 DetachAll)
    case result of
      Right () -> pure ()
      Left err -> do
        gone <- withdrawn
        unless gone (E.throwIO err)
        ended <- timeout 60000000 awaitEnd
        unless (isJust ended) (fail "netd did not end")
        -- Detaching allocates no port.
        withServer (Config 0 0) (refreshAttachments True)
  where
    awaitEnd = do
      unit <- unitState "idr-mesh-netd"
      unless (any ((`elem` ["inactive", "failed"]) . unitActive) unit) (Conc.threadDelay 200000 >> awaitEnd)

-- Port allocation runs one workload at a time, and each keeps its lock while it
-- waits for that. The others can meanwhile confirm the leases of singletons.
republishUnusable :: (Server es) => Eff es ()
republishUnusable = do
  (attached, ordinary) <- liftIO runningWorkloads
  background $ withEffToIO (ConcUnlift Persistent Unlimited) $ \run ->
    pooledForConcurrentlyN_ 8 (ordinary ++ attached) $ \ns -> run (trySync (republish ns) >>= either (logLine . describe) pure)

-- The attached workloads, whose number a runtime decides, and the others.
runningWorkloads :: IO ([NS.Workload], [NS.Workload])
runningWorkloads = do
  files <- listIfPresent statusDirectory
  pure $
    partition
      (isJust . A.slot . NS.serviceName)
      [ns | file <- files, takeExtension file == ".json", Right ns <- [NS.parseService (dropExtension file)]]

-- A status this release cannot read, for example one an older or newer
-- release wrote before a switch, is published again from the applied state.
-- Until then the agent neither registers nor retires that workload. The DNS
-- zone stays as it is until the agent's next desired state. A running workload
-- whose port a changed range leaves out gets another one the same way: the
-- firewall no longer lets peers reach the old port.
republish :: (Server es) => NS.Workload -> Eff es ()
republish ns = workload ns $ do
  Config {firstPort, lastPort} <- asks config >>= liftIO . readIORef
  let file = statusFile (NS.serviceName ns)
  up' <- liftIO (doesFileExist file)
  current <- liftIO (readSaved statusVersion file)
  let usable = any (\s -> port s >= firstPort && port s <= lastPort) (current :: Maybe Status)
  when (up' && not usable) $ do
    allocatePort ns
    outcome <- liftIO (stored ns) >>= applyState PSK.KeepLast ns Nothing
    persist ns outcome
    liftIO (publish ns outcome)
    -- Its peers send to the old port until they hear from the new one or
    -- read it in etcd.
    when (isJust current) $ liftIO (WG.announce ns)

data Wake = Stopped | Pending | Idle

-- A request arrives while a previous connection is being served, or within
-- the idle period; otherwise systemd keeps the socket and starts netd again.
-- Only the wait times out, so an accepted connection is never dropped. Once
-- stopped, netd accepts nothing more and exits when its work is done, so a
-- restart never cuts a request short. Connections are numbered in the order
-- they are accepted.
acceptUntilIdle :: (Server es) => TVar Bool -> Socket -> Integer -> Eff es ()
acceptUntilIdle stopped listener n = do
  counter <- asks active
  wake <- liftIO $ do
    (readable, unregister) <- withFdSocket listener (threadWaitReadSTM . fromIntegral)
    idle <- registerDelay 60000000
    let stop = readTVar stopped >>= check
        timedOut = readTVar idle >>= check
    STM.atomically ((Stopped <$ stop) `orElse` (Pending <$ readable) `orElse` (Idle <$ timedOut))
      `E.finally` unregister
  case wake of
    Pending -> do
      -- A failed accept must not end netd while other requests are applied.
      accepted <- trySync (liftIO (accept listener))
      case accepted of
        Right (conn, _) -> background (answer n conn `finally` liftIO (close conn))
        Left err -> do
          logLine ("Could not accept a netd request: " ++ describe err)
          threadDelay 1000000
      acceptUntilIdle stopped listener (n + 1)
    Idle -> do
      busy <- readTVarIO counter
      unwritten <- asks pending >>= readTVarIO
      -- Key stores that could not be written are retried while netd stays.
      forM_ (Map.keys unwritten) $ \name -> background (locked name (pure ()))
      unless (busy == 0 && Map.null unwritten) (acceptUntilIdle stopped listener n)
    Stopped -> do
      liftIO (STM.atomically (readTVar counter >>= check . (== 0)))
      unwritten <- asks pending >>= readTVarIO
      forM_ (Map.keys unwritten) $ \name -> locked name (pure ())
      lost <- asks pending >>= readTVarIO
      unless (Map.null lost) . logLine $
        "Stopping with unwritten key stores for " ++ unwords (Map.keys lost)

-- Runs work in its own thread; netd does not go idle until it ends.
background :: (Server es) => Eff es () -> Eff es ()
background work = do
  counter <- asks active
  atomically (modifyTVar' counter (+ 1))
  let done result = do
        either (logLine . describe) pure result
        atomically (modifyTVar' counter (subtract 1))
  void (forkFinally work done)

-- NSS can lose the dynamic user under load. Ask the service manager
-- directly and reuse its answer only for that invocation. Neither another
-- process in the socket group nor a recycled UID can confirm a lease.
isAgent :: IORef (Maybe (String, Integer, Integer)) -> (Integer, Integer) -> IO Bool
isAgent cache (pid, uid) = do
  let unit = "idr-mesh-agent.service"
      invocation = readSymbolicLink ("/run/systemd/units/invocation:" ++ unit)
  result <- Common.trySync $ do
    current <- invocation
    let identity = Just (current, pid, uid)
    known <- readIORef cache
    if known == identity
      then pure True
      else do
        fields <- lines <$> readChild "systemctl" ["show", "--property=InvocationID,MainPID,UID", unit]
        let verified = all (`elem` fields) ["InvocationID=" ++ current, "MainPID=" ++ show pid, "UID=" ++ show uid]
        same <- (== current) <$> invocation
        when (verified && same) (writeIORef cache identity)
        pure (verified && same)
  pure (either (const False) id result)

-- Only root may manage workloads; the agent may send its own requests.
answer :: (Server es) => Integer -> Socket -> Eff es ()
answer n conn = do
  (pid, uid, _) <- liftIO (getPeerCredential conn)
  let timed action = timeout 10000000 action >>= maybe (fail "Timed out reading a netd request") pure
      receive prefix = do
        rest <- timed (receiveAll conn)
        either fail pure (eitherDecodeStrict' (prefix <> rest))
      withFd = do
        raw <- timed (recvFd conn)
        when (raw < 0) (fail "Missing namespace descriptor")
        let fd = Fd raw
        setFdOption fd CloseOnExec True `E.onException` closeFd fd
        pure fd
      privileged r = case r of
        Fence {} -> True
        Address ns _ -> isJust (A.slot (NS.serviceName ns))
        Desired ns _ -> isJust (A.slot (NS.serviceName ns))
        Deliver ns _ -> isJust (A.slot (NS.serviceName ns))
        _ -> False
      handle = do
        opening <- liftIO (timed (recv conn 1))
        if opening == "!" && uid == Just 0
          then bracket (liftIO withFd) (liftIO . closeFd) $ \fd -> do
            r <- liftIO (sendAll conn "!" >> receive BS.empty)
            case r of
              Attach template k label -> attachNamespace template k label fd
              _ -> liftIO (fail "Unexpected namespace descriptor")
          else do
            r <- liftIO (receive opening)
            allowed <-
              if uid /= Just 0 && privileged r
                then do
                  cache <- asks agentIdentity
                  let peer = (,) <$> fmap toInteger pid <*> fmap toInteger uid
                  liftIO (maybe (pure False) (isAgent cache) peer)
                else pure (uid == Just 0 || unprivileged r)
            unless allowed (liftIO (fail "Netd request not permitted"))
            perform n r
  reply <- either (Failed . describe) (const Done) <$> trySync handle
  case reply of
    Failed message -> logLine message
    Done -> pure ()
  liftIO (sendAll conn (BL.toStrict (encode reply)))

-- `n` is the request's connection number.
perform :: (Server es) => Integer -> Request -> Eff es ()
perform n = \case
  Attach {} -> liftIO (fail "An attachment needs a namespace descriptor")
  Detach k -> withAttachment k (mapM_ detachNamespace)
  Readiness k state -> withAttachment k $ \found -> case found of
    Just e | A.phase e == A.Attached -> unless (A.health e == state) (liftIO (A.store e {A.health = state}))
    _ -> liftIO (fail "Inactive mesh attachment")
  Adopt k generation -> withAttachment k $ \found -> case found of
    Just e | A.phase e == A.Attached -> do
      let ns = A.workload e
      locked (NS.serviceName ns) . liftIO $ Trust.adopt k generation (reportTrust ns)
    _ -> liftIO (fail "Inactive mesh attachment")
  RefreshAttachments -> refreshAttachments False
  DetachAll -> refreshAttachments True
  Up ns -> workload ns (up ns)
  Down ns -> locked (NS.serviceName ns) (down ns)
  MigrateTransport ns -> workload ns (migrateTransport ns)
  Apply ns -> workload ns (reapply ns)
  Desired ns desired -> workload ns . turnOf ns $ checkActive ns >> desire n ns desired
  Address ns ident -> locked (NS.serviceName ns) . turnOf ns $ checkActive ns >> assign ns ident
  Prune -> prune
  Deliver ns delivery -> locked (NS.serviceName ns) (checkActive ns >> deliverValues n ns delivery)
  Prepare ns -> locked (NS.serviceName ns) (prepareValues ns)
  Refresh -> refresh
  Started ns -> locked (NS.serviceName ns) (startedWith ns)
  Report ns name fingerprints -> locked (NS.serviceName ns) (reportOwn ns name fingerprints)
  Leases ns prefix service leases -> locked (NS.serviceName ns) (liftIO (inventoryEntry ns >>= \entry -> Shared.describeLeases (NS.serviceName ns) entry (prefix, service) leases))
  Fence ns prefix service key generation end -> case end of
    Nothing -> do
      members <- locked (NS.serviceName ns) (liftIO (Singleton.surrender ns generation))
      liftIO (Singleton.awaitStop members)
    Just until' -> locked (NS.serviceName ns) . liftIO $ do
      entry <- inventoryEntry ns
      current <- readStatus (NS.serviceName ns)
      unless (Inventory.id entry == service && Inventory.ipv6Prefix entry == prefix && (publicKey <$> current) == Just key) $
        fail "Singleton grant for a different workload identity"
      case Inventory.singleton entry of
        Just cfg -> Singleton.grant ns entry cfg generation until'
        Nothing -> fail "Workload is not a singleton candidate"
  Expire ns -> locked (NS.serviceName ns) (liftIO (Singleton.expire ns))

-- Taken last, under the locks of one attachment.
turn :: (Server es) => Eff es a -> Eff es a
turn action = do
  slots <- asks attaching
  withEffToIO (ConcUnlift Persistent Unlimited) $ \run -> Common.withSlot slots (const (run action))

-- Ordinary workloads never wait for attachments.
turnOf :: (Server es) => NS.Workload -> Eff es a -> Eff es a
turnOf ns = if isJust (A.slot (NS.serviceName ns)) then turn else id

-- Serialize by runtime key even when a second caller names a different
-- template. Lock the namespace too while checking for an existing tunnel.
withAttachment :: (Server es) => A.Key -> (Maybe A.Entry -> Eff es a) -> Eff es a
withAttachment k action =
  exclusive ("/attachment/" ++ T.unpack (A.keyText k)) (liftIO (A.readEntry k) >>= action)

checkActive :: (Server es) => NS.Workload -> Eff es ()
checkActive ns = do
  let name = NS.serviceName ns
  when (isJust (A.slot name)) $ do
    live <- liftIO (A.current name)
    declared <- asks inventoryOf >>= liftIO
    unless (maybe False (selected declared) live) $ liftIO (fail "Stale mesh attachment")

selected :: Inventory.Inventory -> A.Entry -> Bool
selected inventory e = case Inventory.lookupService (NS.serviceName (A.workload e)) inventory of
  Just t -> A.service e == Inventory.id t && A.mesh e == Inventory.ipv6Prefix t
  Nothing -> False

attachNamespace :: (Server es) => A.Template -> A.Key -> Maybe InstanceName -> Fd -> Eff es ()
attachNamespace template k label fd = withAttachment k $ \previous -> do
  inode <- liftIO (A.namespaceInode fd)
  exclusive ("/namespace/" ++ show inode) $ do
    inventory <- asks inventoryOf >>= liftIO
    policy <-
      maybe (liftIO (fail "Unknown mesh template")) (pure . Inventory.policy) $
        Map.lookup (A.templateName template) (Inventory.templates inventory)
    let ns = A.instanceWorkload k template
    alias <- liftIO (Firewall.owner ns)
    let entry = A.Entry k template (Inventory.ipv6Prefix policy) (Inventory.id policy) label inode alias A.Checking R.unknown
        e = fromMaybe entry previous
    unless (e {A.phase = A.Checking, A.health = R.unknown} == entry) $
      liftIO (fail "Mesh attachment identity changed")
    when (A.phase e `elem` [A.Fencing, A.Fenced]) $ liftIO (fail "Mesh attachment is being removed")
    slots <- asks occupied
    Config {firstPort, lastPort} <- asks config >>= liftIO . readIORef
    let capacity = lastPort - firstPort + 1 - Map.size (Inventory.services inventory)
        reserve = do
          held <- readTVar slots
          when (Set.notMember k held && Set.size held >= capacity) $
            STM.throwSTM (userError "Mesh attachment capacity exhausted")
          STM.writeTVar slots (Set.insert k held)
        releaseAbsent = do
          left <- liftIO (A.readEntry k)
          when (left == Nothing) $ atomically (modifyTVar' slots (Set.delete k))
    workload ns $ do
      atomically reserve
      flip finally releaseAbsent $ do
        when (previous == Nothing) (liftIO (A.store e))
        liftIO (A.reserve e `E.onException` when (A.phase e == A.Checking) (A.erase e))
        liftIO (A.pin e fd)
        activateAttachment e

activateAttachment :: (Server es) => A.Entry -> Eff es ()
activateAttachment e = turn $ do
  let ns = A.workload e
  lock <- asks firewallLock
  liftIO (A.reserve e)
  when (A.phase e == A.Checking) $ liftIO $ do
    -- The intent precedes creation. Once creation starts, a retry is
    -- allowed to finish a partially configured WireGuard device.
    taken <- Device.present (NS.Pinned ns)
    when taken $ do
      A.unpin e
      A.erase e
      fail "Network namespace already has a mesh interface"
    A.store e {A.phase = A.Connecting}
  liftIO (A.announce ns >> Firewall.install lock ns)
  if A.phase e == A.Attached
    then do
      present <- liftIO (Device.present (NS.Pinned ns))
      if present then reapply ns else up ns
    else up ns
  publishTrust ns (A.key e) Nothing

-- Close the packet path before dropping the registration and pins. A
-- missing manager or unavailable etcd cannot postpone local withdrawal.
detachNamespace :: (Server es) => A.Entry -> Eff es ()
detachNamespace e = do
  let ns = A.workload e
      name = NS.serviceName ns
  exclusive ("/namespace/" ++ show (A.inode e)) . exclusive name . turn $ do
    lock <- asks firewallLock
    unless (A.phase e `elem` [A.Checking, A.Fenced]) $ liftIO $ do
      A.store e {A.phase = A.Fencing}
      pinned <- A.pinned e
      unless pinned (fail "Lost the reference to an attached network namespace")
      A.reserve e
      Netns.remove ns
      removeIfExists (statusFile name)
      Firewall.remove lock ns (A.ownerAlias e)
      A.store e {A.phase = A.Fenced}
    queue <- asks pending
    seen <- asks newest
    delivered <- asks newestDelivery
    atomically $ do
      modifyTVar' queue (Map.delete name)
      modifyTVar' seen (Map.delete name)
      modifyTVar' delivered (Map.delete name)
    liftIO $ do
      A.unpin e
      mapM_ removePathForcibly [keysDirectory ns, runtime ns, pskRoot </> name]
      A.erase e
    slots <- asks occupied
    atomically (modifyTVar' slots (Set.delete (A.key e)))

refreshAttachments :: (Server es) => Bool -> Eff es ()
refreshAttachments stopping = do
  keys' <- liftIO A.listing
  failed <- withEffToIO (ConcUnlift Persistent Unlimited) $ \run ->
    fmap concat . pooledForConcurrentlyN 8 keys' $ \k -> run $ do
      result <- trySync $ withAttachment k $ mapM_ $ \e -> do
        ended <- if stopping then pure True else obsolete e
        if ended
          then detachNamespace e
          else do
            pinned <- liftIO (A.pinned e)
            if not pinned && A.phase e == A.Checking
              then detachNamespace e
              else do
                unless pinned (liftIO (fail "Missing pinned namespace"))
                exclusive ("/namespace/" ++ show (A.inode e)) $
                  workload (A.workload e) (activateAttachment e)
      case result of
        Right () -> pure []
        Left err -> [A.keyText k] <$ logFailure "Could not update attached namespace" err
  unless (null failed) $ liftIO (fail ("Could not update attachments: " ++ show failed))

-- Its template is gone, or its removal was interrupted.
obsolete :: (Server es) => A.Entry -> Eff es Bool
obsolete e = do
  inventory <- asks inventoryOf >>= liftIO
  pure (not (selected inventory e) || A.phase e `elem` [A.Fencing, A.Fenced])

-- Work on one workload never overlaps. It starts by writing the workload's
-- pending key stores. Work that reads them fails while they cannot be
-- written, so it never reads or replaces an older store.
workload :: (Server es) => NS.Workload -> Eff es a -> Eff es a
workload ns action = exclusive (NS.serviceName ns) $ do
  written <- flush (NS.serviceName ns)
  unless written (liftIO (fail "Could not write the workload's key stores"))
  action

-- Work that does not read the key stores goes on when they cannot be written.
locked :: (Server es) => String -> Eff es a -> Eff es a
locked name action = exclusive name (flush name >> action)

-- A store that cannot be written stays pending and is logged. Returns whether
-- every pending store was written.
flush :: (Server es) => String -> Eff es Bool
flush name = do
  queue <- asks pending
  writes <- atomically (stateTVar queue (\held -> (Map.findWithDefault Map.empty name held, Map.delete name held)))
  failed <- Map.traverseMaybeWithKey write writes
  unless (Map.null failed) $ atomically (modifyTVar' queue (Map.insertWith (flip Map.union) name failed))
  pure (Map.null failed)
  where
    write path contents = do
      result <- trySync (liftIO (durableWrite (Just 0o600) path contents))
      case result of
        Right () -> pure Nothing
        Left err -> Just contents <$ logLine ("Could not write " ++ path ++ ": " ++ describe err)

keysDirectory :: NS.Workload -> FilePath
keysDirectory ns = "/run/idr-mesh-keys" </> NS.serviceName ns

-- The instance netd assigned an address for; see `encodeState`.
instanceVersion :: Int
instanceVersion = 1

runtime, desiredFile, instanceFile, reportsFile, labelsFile :: NS.Workload -> FilePath
runtime = appliedDirectory . NS.serviceName
desiredFile ns = runtime ns </> "desired.json"
instanceFile ns = runtime ns </> "instance-id.json"
-- What the workload relies on of shared values, for its status.
reportsFile ns = runtime ns </> "reports.json"
-- The members' further labels that the workload's zone and hosts file last told
-- of, which outlive netd as they do.
labelsFile ns = runtime ns </> "labels.json"

-- See `encodeState`.
reportsVersion :: Int
reportsVersion = 1

-- See `encodeState`.
labelsVersion :: Int
labelsVersion = 1

readReports :: NS.Workload -> IO (Map Text [Text])
readReports ns = fromMaybe Map.empty <$> readSaved reportsVersion (reportsFile ns)

readLabels :: NS.Workload -> IO Shared.Labels
readLabels ns = maybe mempty (first Map.fromList) <$> readSaved labelsVersion (labelsFile ns)

-- Stores the workload's reports and publishes them in its status, if it is
-- up.
updateReports :: NS.Workload -> (Map Text [Text] -> Map Text [Text]) -> IO ()
updateReports ns change = do
  prepare ns
  reports <- change <$> readReports ns
  -- Only a workload with reports has the file.
  if Map.null reports
    then removeIfExists (reportsFile ns)
    else atomicWritePrivate (reportsFile ns) (encodeState reportsVersion reports)
  current <- readSaved statusVersion (statusFile (NS.serviceName ns))
  forM_ current $ \status -> writeStatus ns status {reports = Just reports}

pskRoot :: FilePath
pskRoot = "/var/lib/idr-mesh-psk"

paths :: NS.Workload -> Apply.Paths
paths ns =
  Apply.Paths
    { Apply.settings = Inventory.settingsFile (NS.serviceName ns),
      Apply.keyStore = pskRoot </> NS.serviceName ns,
      Apply.pskStatus = runtime ns </> "psk.json"
    }

prepare :: NS.Workload -> IO ()
prepare ns = do
  createDirectoryIfMissing True (runtime ns)
  setFileMode (runtime ns) 0o700

stored :: NS.Workload -> IO (Maybe D.Desired)
stored = readState desiredVersion . desiredFile

-- Keys, namespace, link and port. The workload gets its registered address and
-- the peers of the last desired state back at once, unless it now runs
-- another service, so that its DNS view answers before it starts. A namespace
-- recreated after a Down has new keys, which the peers install once the agent
-- registered them; WireGuard repeats its handshake until then.
up :: (Server es) => NS.Workload -> Eff es ()
up ns = do
  liftIO (Shared.stale (NS.serviceName ns))
  liftIO (keys (keysDirectory ns) >> Netns.create ns (keysDirectory ns </> "private-key"))
  allocatePort ns
  liftIO (prepare ns)
  configured <- liftIO (readJson (Apply.settings (paths ns)))
  let service = settingsId configured
  registered <- liftIO (readState instanceVersion (instanceFile ns))
  inventory <- asks inventoryOf >>= liftIO
  let candidate = Inventory.lookupService (NS.serviceName ns) inventory >>= Inventory.singleton
  case registered of
    Just (owner, ident) | owner == service && ident /= singletonInstance && not (isJust candidate) -> address ns configured ident
    Just _ -> liftIO (mapM_ removeIfExists [instanceFile ns, desiredFile ns])
    Nothing -> pure ()
  -- Up is not ordered after the secrets, so it keeps the last readable keys.
  liftIO (stored ns) >>= converge PSK.KeepLast ns Nothing

-- Keeps a port in the range.
allocatePort :: (Server es) => NS.Workload -> Eff es ()
allocatePort ns = do
  Config {firstPort, lastPort} <- asks config >>= liftIO . readIORef
  lock <- asks ports
  liftIO (withMVar lock (\_ -> Netns.allocatePort ns firstPort lastPort))

-- Only the opt-in live migration installs this helper. Serialize the cutover
-- with peer updates, singleton grants and namespace removal.
migrateTransport :: (Server es) => NS.Workload -> Eff es ()
migrateTransport ns = do
  present <- liftIO (NS.available (NS.Pinned ns))
  when present $ do
    let helper = "/etc/idr-mesh/bin/migrate-transport"
        name = NS.serviceName ns
    result <- liftIO (readChild helper ["replace", name])
    unless (result == "completed\n") $ do
      liftIO (WG.setPrivateKey ns (keysDirectory ns </> "private-key"))
      allocatePort ns
      liftIO (callChild helper ["restore", name])
      liftIO (stored ns) >>= converge PSK.KeepLast ns Nothing
      liftIO (callChild helper ["finish", name])

-- The next Up creates new keys. A peer that initiates then sees a new key and
-- starts a fresh handshake, instead of keeping a session with the removed link
-- until its next rekey. The PSK report belongs to the removed key. The stored
-- desired state stays for the next Up, whose agreed PSKs the agent's next
-- desired state corrects where the new key changes them.
down :: (Server es) => NS.Workload -> Eff es ()
down ns = do
  closed <- liftIO (Common.trySync (Singleton.withdraw ns))
  either (logLine . ("Closing singleton during namespace removal: " ++) . describe) pure closed
  liftIO $ do
    removeIfExists (statusFile (NS.serviceName ns))
    Shared.stale (NS.serviceName ns)
    Netns.remove ns
    removePathForcibly (keysDirectory ns)
    mapM_ removeIfExists [Apply.pskStatus (paths ns), reportsFile ns]
  -- Its linked workloads no longer resolve the services it forwarded.
  cleared <- trySync . liftIO $ do
    configured <- optionalFile (readJson (Apply.settings (paths ns)))
    dns <- readDns
    forM_ configured $ \c -> writeRouted dns ns (Apply.forwarded c) Map.empty []
  either (logLine . ("Could not clear forwarded DNS zones: " ++) . describe) pure cleared

-- Apply runs after the workload's secret targets, so an unreadable credential
-- revokes its link.
reapply :: (Server es) => NS.Workload -> Eff es ()
reapply ns = liftIO (prepare ns >> stored ns) >>= converge PSK.Revoke ns Nothing

-- A desired state that a newer connection overtook on its way to the
-- workload's lock changes nothing. The state is stored once it is applied, so
-- the next request compares against it even if publishing the status fails.
desire :: (Server es) => Integer -> NS.Workload -> D.Desired -> Eff es ()
desire n ns desired = do
  newest <- asks newest
  let name = NS.serviceName ns
      claim seen = (Map.lookup name seen, Map.insertWith max name n seen)
  before <- atomically (stateTVar newest claim)
  unless (any (> n) before) $ do
    previous <- liftIO (prepare ns >> stored ns)
    outcome <- applyState PSK.KeepLast ns previous (Just desired)
    persist ns outcome
    liftIO (atomicWritePrivate (desiredFile ns) (encodeState desiredVersion desired))
    finish ns outcome

assign :: (Server es) => NS.Workload -> InstanceId -> Eff es ()
assign ns ident = do
  configured <- liftIO (prepare ns >> readJson (Apply.settings (paths ns)))
  previous <- liftIO (readSaved instanceVersion (instanceFile ns))
  address ns configured ident
  let current = (settingsId configured, ident)
  when (previous /= Just current) $ do
    service <- liftIO (inventoryEntry ns)
    let units = Inventory.restartOnAddressChange service
    -- The namespace may already have its old address from up. Queue
    -- recovery without waiting for a service that needs this registration.
    when (isJust previous && not (null units)) $
      liftIO (callChild "systemctl" (["--no-block", "try-restart", "--"] ++ map (++ ".service") units))
    liftIO $ do
      atomicWritePrivate (instanceFile ns) (encodeState instanceVersion current)
      live <- readStatus (NS.serviceName ns)
      forM_ live $ \status -> writeStatus ns status {addressed = Just current}
    when (isJust (A.slot (NS.serviceName ns))) (reapply ns)

address :: (Server es) => NS.Workload -> Settings -> InstanceId -> Eff es ()
address ns configured ident =
  liftIO (Netns.configureAddress ns (settingsId configured) (settingsPrefix configured) ident)

-- The workload's entry in the inventory, which its values follow.
inventoryEntry :: NS.Workload -> IO Inventory.Service
inventoryEntry ns = do
  inventory <- Inventory.readInventory
  let name = NS.serviceName ns
  maybe (fail (name ++ " is not in the mesh inventory")) pure (Inventory.lookupService name inventory)

-- A changed value the workload follows reloads it, if it can be. Values that
-- a newer connection overtook on their way to the workload's lock, as from a
-- worker the agent replaced, change nothing.
deliverValues :: (Server es) => Integer -> NS.Workload -> Sharing.Delivery -> Eff es ()
deliverValues n ns delivery = do
  newest <- asks newestDelivery
  let name = NS.serviceName ns
      claim seen = (Map.lookup name seen, Map.insertWith max name n seen)
  before <- atomically (stateTVar newest claim)
  unless (any (> n) before) $ case A.slot name of
    Just (k, _) -> publishTrust ns k (Just delivery)
    Nothing -> do
      service <- liftIO (inventoryEntry ns)
      liftIO $ do
        prepare ns
        -- Fresh only for the namespace that now runs: a convergence that served
        -- an earlier one, before the agent noticed its new key, delivers its own.
        current <- readStatus name
        let fresh = isJust (Sharing.deliveryFresh delivery) && (publicKey <$> current) == Sharing.deliveryFresh delivery
        due <- Shared.deliver name service delivery fresh
        when due $ Shared.reload name
      relabel ns service

-- Publishes a running workload's labels where they changed.
relabel :: (Server es) => NS.Workload -> Inventory.Service -> Eff es ()
relabel ns service = do
  let name = NS.serviceName ns
  changed <- liftIO $ do
    up' <- doesFileExist (statusFile name)
    now <- Shared.labels name service
    told <- readLabels ns
    pure (up' && told /= now)
  when changed $ do
    written <- flush name
    if written
      then liftIO (stored ns) >>= converge PSK.KeepLast ns Nothing
      else liftIO (fail ("The new labels of " ++ name ++ " wait for its key stores"))

-- The certificates that an attachment's template grants, for its caller to
-- read.
publishTrust :: (Server es) => NS.Workload -> A.Key -> Maybe Sharing.Delivery -> Eff es ()
publishTrust ns k delivery = do
  let name = NS.serviceName ns
  inventory <- asks inventoryOf >>= liftIO
  service <- maybe (liftIO (fail "Unknown mesh template")) pure (Inventory.lookupService name inventory)
  trusted <- liftIO $ do
    prepare ns
    mapM_ (Shared.checkDelivery name service) delivery
    Shared.granted service . maybe id Shared.received delivery <$> Shared.recorded name service
  exclusive Trust.bundles . liftIO $ Trust.publish k service trusted (reportTrust ns)
  liftIO $ Shared.writeRecord name service trusted

-- Each delivery asks for it, so an unchanged report writes nothing.
reportTrust :: NS.Workload -> Map Text [Text] -> IO ()
reportTrust ns current = do
  previous <- readReports ns
  unless (previous == current) $ updateReports ns (const current)

-- A workload starts: it relies on the certificates that it now trusts. The
-- reports on its own service's values stay.
startedWith :: (Server es) => NS.Workload -> Eff es ()
startedWith ns = liftIO $ do
  service <- inventoryEntry ns
  loaded <- Shared.trustedFingerprints (NS.serviceName ns) service
  let own = serviceIdText (Inventory.id service) <> "/"
  updateReports ns (\old -> Map.union loaded (Map.filterWithKey (\key _ -> own `T.isPrefixOf` key) old))

-- The certificates of a value of its service that the workload relies on.
reportOwn :: (Server es) => NS.Workload -> Text -> [Fingerprint] -> Eff es ()
reportOwn ns name fingerprints = liftIO $ do
  service <- inventoryEntry ns
  unless (name `elem` Inventory.shared service) $
    fail (NS.serviceName ns ++ " does not share " ++ T.unpack name)
  updateReports ns (Map.insert (serviceIdText (Inventory.id service) <> "/" <> name) (map fingerprintText fingerprints))

prepareValues :: (Server es) => NS.Workload -> Eff es ()
prepareValues ns = liftIO $ do
  service <- inventoryEntry ns
  prepare ns
  due <- Shared.prepare (NS.serviceName ns) service
  when due $ Shared.reload (NS.serviceName ns)

-- Each workload reads the inventory under its lock, so a delivery for a newer
-- one is never undone. One workload's files that cannot be refreshed leave
-- the others, and fail the request. So does a workload that still has no port
-- in a changed range, for the caller to try again.
refresh :: (Server es) => Eff es ()
refresh = do
  inventoryNow <- liftIO Inventory.cachedReader
  configured <- liftIO inventoryNow
  settings <- asks config
  liftIO . forM_ (Inventory.transportPorts configured) $ writeIORef settings . uncurry Config
  (attached, _) <- liftIO runningWorkloads
  -- An instance whose template left the inventory is about to be detached.
  let known name = isJust (Inventory.lookupService name configured)
      names = Map.keys (Inventory.services configured) ++ filter known (map NS.serviceName attached)
  failed <- withEffToIO (ConcUnlift Persistent Unlimited) $ \run ->
    fmap concat . pooledForConcurrentlyN 8 names $ \name -> run $ do
      refreshed <- trySync $ do
        ns <- liftIO (either fail pure (NS.parseService name))
        locked name $ do
          inventory <- liftIO inventoryNow
          forM_ (Map.lookup name (Inventory.services inventory)) $ \service -> do
            liftIO $ do
              prepare ns
              due <- Shared.refresh name service
              when due $ Shared.reload name
            relabel ns service
        republish ns
      case refreshed of
        Right () -> pure []
        Left err -> [name] <$ logLine ("Could not refresh the shared values of " ++ name ++ ": " ++ describe err)
  unless (null failed) . liftIO . fail $ "Could not refresh the shared values of " ++ unwords failed

-- A workload's key stores, applied state and shared values go once it left
-- the inventory and is down. A namespace can be attached while a deployment
-- removes its template, after the others were detached. It goes here, as the
-- agent asks for this once it has read the new inventory.
prune :: (Server es) => Eff es ()
prune = do
  exclusive Trust.bundles (liftIO Trust.sweep)
  inventory <- liftIO Inventory.readInventory
  names <- liftIO (Set.fromList . concat <$> mapM listIfPresent [pskRoot, appliedRoot, sharedDirectory])
  forM_ (Set.filter (`Map.notMember` Inventory.services inventory) names) $ \name ->
    locked name $ do
      -- A deployment may have brought it back meanwhile.
      up' <- liftIO (doesFileExist (statusFile name))
      current <- asks inventoryOf >>= liftIO
      unless (up' || Map.member name (Inventory.services current)) $ do
        liftIO (mapM_ (removePathForcibly . (</> name)) [pskRoot, appliedRoot, sharedDirectory])
        queue <- asks pending
        atomically (modifyTVar' queue (Map.delete name))
  keys' <- liftIO A.listing
  forM_ keys' $ \k -> do
    result <- trySync . withAttachment k $ mapM_ $ \e -> do
      ended <- obsolete e
      when ended (detachNamespace e)
    either (logFailure "Could not detach a withdrawn namespace") pure result

-- Without a desired state only declarations are applied.
converge ::
  (Server es) =>
  PSK.Unreadable ->
  NS.Workload ->
  Maybe D.Desired ->
  Maybe D.Desired ->
  Eff es ()
converge unreadable ns previous desired = do
  outcome <- applyState unreadable ns previous desired
  persist ns outcome
  finish ns outcome

applyState ::
  (Server es) =>
  PSK.Unreadable ->
  NS.Workload ->
  Maybe D.Desired ->
  Maybe D.Desired ->
  Eff es Apply.Outcome
applyState unreadable ns previous desired = do
  select <- asks selection
  liftIO (Apply.apply select unreadable ns (paths ns) previous desired)

-- Writes the changed key stores durably in the background. An fsync can take
-- long, so the apply, its reply and other workloads do not wait for it. Work
-- already waiting for the workload writes them first, and netd stays until
-- they are written, or until it is stopped.
persist :: (Server es) => NS.Workload -> Apply.Outcome -> Eff es ()
persist ns outcome = do
  let writes = Map.fromList (Apply.keyStores outcome)
      name = NS.serviceName ns
  unless (null writes) $ do
    queue <- asks pending
    -- A later apply's contents replace an earlier one's.
    atomically (modifyTVar' queue (Map.insertWith Map.union name writes))
    background (locked name (pure ()))

-- Publishes the workload's status and DNS zones, including those of the
-- services it forwards in its linked workloads' views.
finish :: (Server es) => NS.Workload -> Apply.Outcome -> Eff es ()
finish ns outcome | Just (k, _) <- A.slot (NS.serviceName ns) = liftIO $ do
  current <- A.readEntry k >>= maybe (fail "Missing attached namespace") pure
  unless (A.workload current == ns && A.phase current `elem` [A.Connecting, A.Attached]) (fail "Attachment was withdrawn")
  assigned <- readSaved instanceVersion (instanceFile ns)
  let ready = Apply.serving outcome
      peers = [object ["service" .= service, "address" .= at, "name" .= label, "weight" .= (Map.lookup service ready >>= Map.lookup at)] | (service, at, label) <- Apply.installed outcome]
      addr = do
        (owner, ident) <- assigned
        guard (owner == A.service current)
        pure (meshAddress (A.mesh current) owner ident)
      view = object ["key" .= k, "template" .= A.template current, "service" .= A.service current, "name" .= A.label current, "address" .= addr, "aliases" .= Map.fromList (Apply.named outcome), "peers" .= peers]
      content = encodeState 1 view
  previous <- Common.readOptionalFile (A.viewFile k)
  unless (previous == Just content) (atomicWriteWithMode 0o600 (A.viewFile k) content)
  when (A.phase current /= A.Attached) (A.store current {A.phase = A.Attached})
  publish ns outcome
finish ns outcome = liftIO $ do
  publish ns outcome
  let serving = Apply.serving outcome
  service <- describePeers ns outcome serving
  dns <- readDns
  let name = NS.serviceName ns
      own = [(owner, at, Just label) | Just (owner, at, label) <- [Apply.localName outcome]]
      members = Apply.installed outcome ++ own
  -- A failure here leaves the members' own names in the zone.
  known <- Common.trySync (maybe (pure mempty) (Shared.labels name) service) >>= either (\err -> mempty <$ Common.logLine ("Could not label the members of " ++ name ++ ": " ++ describe err)) pure
  forM_ (Map.lookup name (views dns)) $ \z -> do
    let labelled = [(Inventory.id entry, at, Just label) | Just entry <- [service], (at, label) <- Shared.further known [(at, n) | (owner, at, Just n) <- members, owner == Inventory.id entry]]
    Dns.writeZone (srv z) (serverAddress z) (zone z) serving members labelled
    Dns.writeNames (serverAddress z) (namesZone z) (Apply.named outcome) serving
  writeRouted dns ns (Apply.forwarding outcome) serving (Apply.installed outcome)
  told <- readLabels ns
  unless (told == known) $
    atomicWritePrivate (labelsFile ns) (encodeState labelsVersion (first Map.toList known))

-- The workload's peer instances and the host's public addresses, for the
-- workload to read. A workload not in the inventory, as one being removed,
-- reads nothing. Returns the workload's entry in the inventory.
describePeers :: NS.Workload -> Apply.Outcome -> Apply.Serving -> IO (Maybe Inventory.Service)
describePeers ns outcome serving = do
  let name = NS.serviceName ns
      failed err = Nothing <$ Common.logLine ("Could not describe the peers of " ++ name ++ ": " ++ describe err)
  -- A failure here leaves the apply itself, and the DNS zones, alone.
  service <- Common.trySync (Map.lookup name . Inventory.services <$> Inventory.readInventory) >>= either failed pure
  forM_ service $ \entry -> do
    result <- Common.trySync $ do
      host <- readSaved Addresses.addressesVersion Addresses.addressesFile
      Shared.describePeers name entry outcome serving (maybe [] Addresses.advertised host)
    either (void . failed) pure result
  pure service

-- Each view only takes the zone of a routed service from the workload it
-- reaches the service through.
writeRouted :: Dns -> NS.Workload -> [(String, [ServiceId])] -> Apply.Serving -> [(ServiceId, Text, Maybe InstanceName)] -> IO ()
writeRouted dns ns forwarding installed members =
  forM_ forwarding $ \(client, services) -> forM_ services $ \service -> do
    let target = do
          z <- Map.lookup client (views dns)
          r <- Map.lookup client (routed dns) >>= Map.lookup service
          guard (router r == Just (NS.serviceName ns))
          pure (z, routedZone r)
    forM_ target $ \(z, path) ->
      Dns.writeRouted (srv z) (serverAddress z) path service (Map.findWithDefault Map.empty service installed) members

publish :: NS.Workload -> Apply.Outcome -> IO ()
publish ns outcome = do
  reports <- readReports ns
  assigned <- readSaved instanceVersion (instanceFile ns)
  writeStatus ns $
    Status
      (Apply.publicKey outcome)
      (Apply.listenPort outcome)
      (Apply.adverts outcome)
      (Apply.switchAt outcome)
      (Just reports)
      assigned

-- An unreadable status is replaced.
writeStatus :: NS.Workload -> Status -> IO ()
writeStatus ns status = do
  current <- readSaved statusVersion (statusFile (NS.serviceName ns))
  unless (current == Just status) $
    atomicWriteWithMode 0o644 (statusFile (NS.serviceName ns)) (encodeState statusVersion status)

-- The DNS server address and zone files of each workload's view.
data Zone = Zone {serverAddress :: Text, zone :: FilePath, namesZone :: FilePath, srv :: Map ServiceId (Map Text Int)}

instance FromJSON Zone where
  parseJSON = withObject "mesh zone" $ \o -> Zone <$> o .: "serverAddress" <*> o .: "zone" <*> o .: "namesZone" <*> o .:? "srv" .!= Map.empty

-- The zone of a service that a view reaches through a linked workload.
data Routed = Routed {router :: Maybe String, routedZone :: FilePath}

instance FromJSON Routed where
  parseJSON = withObject "mesh routed zone" $ \o -> Routed <$> o .: "router" <*> o .: "zone"

-- Each workload's view, and the zones of the services it reaches through
-- linked workloads.
data Dns = Dns {views :: Map String Zone, routed :: Map String (Map ServiceId Routed)}

prepareDns :: IO ()
prepareDns = do
  dns <- readDns
  forM_ (Map.toList (views dns)) $ \(name, z) -> do
    let routes = Map.findWithDefault Map.empty name (routed dns)
    Dns.prepareView (serverAddress z) (zone z) (namesZone z) (Map.toList (fmap routedZone routes))

readDns :: IO Dns
readDns = do
  -- The file is a symlink into the current system generation.
  inventory <- optionalFile (readJson "/etc/idr-mesh/dns.json")
  let parse = parseEither . withObject "mesh DNS inventory" $ \o ->
        Dns <$> o .: "services" <*> o .:? "routed" .!= Map.empty
  maybe (pure (Dns Map.empty Map.empty)) (either fail pure . parse) inventory
