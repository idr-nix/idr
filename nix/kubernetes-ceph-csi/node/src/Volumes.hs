{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedLabels #-}

-- Volumes of one CSI driver for one worker. The driver mounts them in a tree
-- that only the host sees. The worker receives a clone per Pod whose owners
-- are mapped to that Pod's IDs. Kubelet assigns those IDs after it publishes
-- a new Pod's volumes, so a placeholder holds the place until then.
module Volumes (Service (metrics), publishMetrics, owner, start, reconcile, refreshSecrets, stage, unstage, publish, unpublish, stats, expand, currentWorker, withMounts, awaitChange, readRecords, replaced, keyAccepted, digestOf) where

import Api
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.STM
import Control.Exception (bracket, bracket_, mask_, throwIO, uninterruptibleMask_)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (eitherDecodeStrict')
import Data.ByteString.Char8 qualified as BC
import Data.Containers.ListUtils (nubOrd)
import Data.List (sort, union)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, isNothing)
import Data.ProtoLens (defMessage)
import Data.ProtoLens.Labels ()
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (encodeState)
import Kernel
import Keys qualified
import Lens.Micro ((&), (.~), (^.))
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Metrics (Metrics)
import Metrics qualified
import Network.GRPC.Common (GrpcError (..), GrpcException (..))
import Proto.API.Csi qualified as P
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, removeDirectory)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.INotify (Event (..), EventVariety (..), INotify, addWatch, initINotify, removeWatch)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.IO (OpenMode (ReadOnly), cloexec, closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import Types

data Key = VolumeKey Text | TargetKey Target | Slots deriving (Eq, Ord)

data Service = Service
  { settings :: Settings,
    records :: TVar Records,
    saving :: TMVar (),
    busy :: TVar (Set Key),
    inotify :: INotify,
    -- Volumes that wait for kubelet, and since when.
    waiting :: TVar (Map Target Integer),
    metrics :: Metrics,
    api :: Reader
  }

failure :: GrpcError -> Text -> IO a
failure code message = throwIO (GrpcException code (Just message) Nothing [])

recordsFile :: Settings -> FilePath
recordsFile settings = settings.state </> "volumes.json"

-- All of it lives in /run, as no mount outlives a boot either. Without a
-- readable file the service must not guess which volumes are in use.
readRecords :: Settings -> IO Records
readRecords settings = do
  content <- readOptionalFile (recordsFile settings)
  case content of
    Nothing -> pure (Records M.empty M.empty M.empty M.empty M.empty)
    Just raw -> either fail pure (eitherDecodeStrict' raw >>= \(Versioned r) -> pure r)

start :: Settings -> IO Service
start settings = do
  service <- Service settings <$> (readRecords settings >>= newTVarIO) <*> newTMVarIO () <*> newTVarIO S.empty <*> initINotify <*> newTVarIO M.empty <*> Metrics.new <*> newReader settings
  known <- readTVarIO service.records
  forM_ (M.toList known.grants) $ \(target, grant) -> when (maybe True (\v -> isNothing v.slot || isJust v.placeholder) grant.view) $ await service target
  pure service

change :: Service -> (Records -> Records) -> IO ()
change service f = bracket_ (atomically (takeTMVar service.saving)) (atomically (putTMVar service.saving ())) . mask_ $ do
  next <- f <$> readTVarIO service.records
  file <- privateFile (recordsFile service.settings)
  write Atomic (Just 0o600) file (encodeState 1 next)
  atomically (writeTVar service.records next)

-- Kubelet retries an aborted call. The watcher waits instead.
exclusively :: Bool -> Service -> [Key] -> IO a -> IO a
exclusively patient service keys = bracket_ acquire release
  where
    wanted = S.fromList keys
    release = atomically (modifyTVar' service.busy (S.\\ wanted))
    acquire = do
      free <- atomically $ do
        taken <- readTVar service.busy
        let free = S.disjoint wanted taken
        when (patient && not free) retry
        when free (writeTVar service.busy (S.union wanted taken))
        pure free
      unless free (failure GrpcAborted "Another operation on this volume is in progress")

currentWorker :: Settings -> IO Worker
currentWorker settings = do
  content <- readOptionalFile settings.worker
  case content of
    Nothing -> failure GrpcUnavailable "The worker is not running"
    Just raw -> either (failure GrpcUnavailable . T.pack) pure (eitherDecodeStrict' raw)

-- The pin keeps the namespace apart from any later one with its number.
withNamespace :: FilePath -> (Fd -> IO a) -> IO a
withNamespace path = bracket (openFd path ReadOnly defaultFileFlags {cloexec = True}) closeFd

-- The worker's mount namespace, through its init. The start time shows
-- that the PID still was that process once the namespace was open.
withMounts :: Worker -> (Fd -> IO a) -> IO a
withMounts worker action = withNamespace (process </> "ns/mnt") $ \namespace -> do
  started <- tryIOError (BC.readFile (process </> "stat"))
  -- The second field is a name in parentheses, which can contain spaces.
  let fields = either (const []) (BC.words . snd . BC.breakEnd (== ')')) started
  unless (drop 19 (take 20 fields) == [BC.pack (show worker.init.startTime)]) $ failure GrpcUnavailable "The worker has ended"
  action namespace
  where
    process = "/proc/" ++ show worker.init.pid

owner :: Worker -> IO Word
owner worker = maybe (failure GrpcUnavailable "The worker has no root ID") pure (rootId worker)

digestOf :: Text -> Text
digestOf handle = T.pack (show (hash (T.encodeUtf8 handle) :: Digest SHA256))

-- Kubelet derives both paths from the API objects. The worker names them
-- but has no say in them.
stagingPath :: Service -> Worker -> Text -> Text
stagingPath service worker handle =
  T.intercalate "/" [worker.kubelet, "plugins/kubernetes.io/csi", service.settings.driver, digestOf handle, "globalmount"]

targetOf :: Worker -> Text -> IO Target
targetOf worker path = case T.stripPrefix (worker.kubelet <> "/pods/") path of
  Just rest
    | [pod, "volumes", "kubernetes.io~csi", volume, "mount"] <- T.splitOn "/" rest, component pod, component volume -> pure (Target pod volume)
  _ -> failure GrpcInvalidArgument "Expected kubelet's path for a Pod's filesystem volume"

pathOf :: Worker -> Target -> Path
pathOf worker target = Path (T.intercalate "/" [worker.kubelet, "pods", target.pod, "volumes/kubernetes.io~csi", target.volume]) "mount"

privateStage :: Service -> Text -> FilePath
privateStage service handle = service.settings.volumes </> "stage" </> T.unpack (digestOf handle) </> "globalmount"

privateTarget :: Service -> Target -> FilePath
privateTarget service target = service.settings.volumes </> "publish" </> T.unpack target.pod </> T.unpack target.volume </> "mount"

-- The volume's options come from the API server. Only the access mode,
-- which the driver checks, is kubelet's.
capability :: Attached -> P.VolumeCapability -> P.VolumeCapability
capability volume asked =
  defMessage
    & #mount .~ (defMessage & #fsType .~ volume.fsType & #mountFlags .~ volume.mountFlags)
    & #accessMode .~ (asked ^. #accessMode)

filesystem :: Attached -> IO ()
filesystem volume =
  when volume.block $ failure GrpcFailedPrecondition "Raw block volumes need a worker with isolation = \"host\""

stage :: Service -> (P.NodeStageVolumeRequest -> IO ()) -> (P.NodeUnstageVolumeRequest -> IO ()) -> P.NodeStageVolumeRequest -> IO ()
stage service forward undo request = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
      path = privateStage service handle
  unless (request ^. #stagingTargetPath == stagingPath service worker handle) $ failure GrpcInvalidArgument "Unexpected staging path"
  exclusively False service [VolumeKey handle] $ do
    volume <- withMounts worker $ \namespace -> attached service.api worker namespace handle
    filesystem volume
    createDirectoryIfMissing True path
    known <- M.member handle . (.stages) <$> readTVarIO service.records
    -- The driver leaves a staged volume as it is, with its credentials.
    let credential = Credential (credentialDigest (T.encodeUtf8 <$> request ^. #secrets)) <$> volume.stageSecret <*> pure (txt volume.volume ["metadata", "name"]) <*> pure (M.lookup "clusterID" volume.attributes)
    change service $ \r ->
      r
        { stages = M.insert handle volume.attachment r.stages,
          credentials = if known then r.credentials else M.alter (const credential) handle r.credentials
        }
    result <-
      trySync . forward $
        defMessage
          & #volumeId .~ handle
          & #publishContext .~ volume.published
          & #stagingTargetPath .~ T.pack path
          & #volumeCapability .~ capability volume (request ^. #volumeCapability)
          & #secrets .~ (request ^. #secrets)
          & #volumeContext .~ volume.attributes
    case result of
      Right () -> pure ()
      Left e -> do
        -- The driver rolls a failed attempt back. Keep the record if not.
        unless known $ do
          undone <- trySync (undo (unstaging handle path))
          either (logLine . ("Cannot undo a failed stage: " ++) . describe) (const (forget handle)) undone
        throwIO e
  where
    forget = change service . unstaged

unstaged :: Text -> Records -> Records
unstaged handle r = r {stages = M.delete handle r.stages, credentials = M.delete handle r.credentials}

unstaging :: Text -> FilePath -> P.NodeUnstageVolumeRequest
unstaging handle path = defMessage & #volumeId .~ handle & #stagingTargetPath .~ T.pack path

unstage :: Service -> (P.NodeUnpublishVolumeRequest -> IO ()) -> (P.NodeUnstageVolumeRequest -> IO ()) -> P.NodeUnstageVolumeRequest -> IO ()
unstage service unpublishing forward request = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
  unless (request ^. #stagingTargetPath == stagingPath service worker handle) $ failure GrpcInvalidArgument "Unexpected staging path"
  exclusively False service [VolumeKey handle] . withMounts worker $ \namespace ->
    remove service worker namespace unpublishing forward handle

-- Unstages a volume that no Pod on the worker has. Kubelet keeps a Pod's
-- directory until its volumes are gone. Without one it has lost its state
-- and will not withdraw the volume itself.
remove :: Service -> Worker -> Fd -> (P.NodeUnpublishVolumeRequest -> IO ()) -> (P.NodeUnstageVolumeRequest -> IO ()) -> Text -> IO ()
remove service worker namespace unpublishing forward handle = do
  known <- readTVarIO service.records
  -- The waiter can publish under the target lock without the volume lock.
  -- Decide whether to withdraw only after taking that same lock.
  forM_ (holding handle known) $ \target -> exclusively True service [TargetKey target] $ do
    grant <- grantOf service target
    forM_ grant $ \g -> do
      let view = current worker g
      present <- hasPod worker namespace target
      when (Policy.withdraw (isJust view.placeholder) (not (null view.mounts)) present) $ do
        logLine ("Withdrawing a volume that no Pod uses: " ++ T.unpack (label target))
        withdraw service worker namespace unpublishing handle target
        Metrics.released service.metrics
  granted <- not . null . holding handle <$> readTVarIO service.records
  unless (Policy.unstage granted) $ failure GrpcFailedPrecondition "A Pod on this worker still has the volume"
  let path = privateStage service handle
  createDirectoryIfMissing True path
  forward (unstaging handle path)
  change service (unstaged handle)

holding :: Text -> Records -> [Target]
holding handle r = [t | (t, g) <- M.toList r.grants, g.handle == handle]

hasPod :: Worker -> Fd -> Target -> IO Bool
hasPod worker namespace target = do
  found <- tryIOError (withWorkerDirectory namespace (T.unpack (T.intercalate "/" [worker.kubelet, "pods", target.pod])) (const (pure ())))
  case found of
    Right () -> pure True
    Left e | isDoesNotExistError e -> pure False
    Left e -> ioError e

-- Kubelet unstages a volume before its attachment goes. A staged volume
-- without one would otherwise stay in use here while another Node waits.
reconcile :: Service -> (P.NodeUnpublishVolumeRequest -> IO ()) -> (P.NodeUnstageVolumeRequest -> IO ()) -> IO ()
reconcile service unpublishing forward = do
  worker <- currentWorker service.settings
  known <- readTVarIO service.records
  withMounts worker $ \namespace ->
    forM_ (M.toList known.stages) $ \(handle, attachment) -> do
      used <- or <$> mapM (hasPod worker namespace) (holding handle known)
      unless used $ do
        gone <- detached service.api worker namespace handle attachment
        when gone $ do
          result <- trySync . exclusively False service [VolumeKey handle] $ do
            logLine ("Unstaging a volume without an attachment: " ++ T.unpack handle)
            remove service worker namespace unpublishing forward handle
          either (logLine . (("Cannot unstage " ++ T.unpack handle ++ ": ") ++) . describe) pure result

-- Reads the Secrets that the volumes were staged from again, once each,
-- keeping an earlier answer while there is no new one, also across a restart.
-- A rotation leaves a staged volume with its old key until no Pod on the
-- worker uses it. While a Secret holds other credentials than such a volume,
-- asks Ceph each time whether it accepts them: after a leak, the storage role
-- can also replace the key that the Secret still holds. Returns the failures.
refreshSecrets :: Service -> IO [String]
refreshSecrets service = do
  worker <- currentWorker service.settings
  known <- readTVarIO service.records
  let used r = S.fromList [c.secret | c <- M.elems r.credentials]
  answers <- withMounts worker $ \namespace ->
    mapM (\ref -> (ref,) <$> trySync (secretData service.api worker namespace ref)) (S.toList (used known))
  let fields = M.fromList [(ref, values) | (ref, Right (Just values)) <- answers]
      found = credentialDigest <$> fields
      pending =
        nubOrd
          [ (c.secret, cluster, digest)
          | c <- M.elems (M.intersection known.credentials known.stages),
            Just cluster <- [c.cluster],
            Just digest <- [M.lookup c.secret found],
            digest /= c.digest
          ]
  checked <- forM pending $ \entry@(ref, cluster, _) ->
    (entry,) <$> Metrics.observed service.metrics "VerifyKey" (either (const "Failed") (const "ok")) (Keys.verify service.settings.ceph cluster (Keys.clients (M.findWithDefault M.empty ref fields)))
  let answered = M.fromListWith union [(digest, [cluster | Right () <- [result]]) | ((_, cluster, digest), result) <- checked]
      kept r = M.restrictKeys (M.union found r.secrets) (used r)
      trusted r = M.filter (not . null) (M.filterWithKey (\digest _ -> digest `elem` kept r) (M.union answered r.accepted))
  unless (kept known == known.secrets && trusted known == known.accepted) $ change service (\r -> r {secrets = kept r, accepted = trusted r})
  pure $
    ["Cannot read the stage Secret " ++ T.unpack ref ++ ": " ++ describe e | (ref, Left e) <- answers]
      ++ [ "Ceph has not accepted the new CephX key in the Secret " ++ T.unpack ref ++ " for the cluster " ++ T.unpack cluster ++ ", so no Pod moves for it: " ++ why
         | ((ref, cluster, _), Left why) <- checked
         ]

podContext :: Text -> Text
podContext = ("csi.storage.k8s.io/" <>)

publish :: Service -> (P.NodePublishVolumeRequest -> IO ()) -> P.NodePublishVolumeRequest -> IO ()
publish service forward request = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
      context = request ^. #volumeContext
      said key = M.findWithDefault "" (podContext key) context
  target <- targetOf worker (request ^. #targetPath)
  exclusively False service [VolumeKey handle, TargetKey target] . withMounts worker $ \namespace -> do
    volume <- attached service.api worker namespace handle
    filesystem volume
    unless (txt volume.volume ["metadata", "name"] == target.volume) $ failure GrpcPermissionDenied "The target names another volume"
    claim <- claimed service.api worker namespace volume.volume target.pod (said "pod.namespace") (said "pod.name")
    known <- readTVarIO service.records
    unless (M.lookup handle known.stages == Just volume.attachment) $ failure GrpcFailedPrecondition "The volume is not staged"
    let readonly = claim.readonly || request ^. #readonly
        path = privateTarget service target
        before = M.lookup target known.grants
        grant = Grant {handle, readonly, isolated = claim.isolated, grouped = False, view = Nothing, podName = txt claim.object ["metadata", "namespace"] <> "/" <> txt claim.object ["metadata", "name"]}
        facts =
          M.fromList
            [ (podContext "pod.name", txt claim.object ["metadata", "name"]),
              (podContext "pod.namespace", txt claim.object ["metadata", "namespace"]),
              (podContext "pod.uid", target.pod),
              (podContext "serviceAccount.name", txt claim.object ["spec", "serviceAccountName"])
            ]
    forM_ before $ \old ->
      unless (old.handle == handle && old.isolated == claim.isolated && old.readonly == readonly) $
        failure GrpcFailedPrecondition "The target holds a volume with other properties"
    when (isNothing before) . change service $ \r -> r {grants = M.insert target grant r.grants}
    createDirectoryIfMissing True (takeDirectory path)
    forward $
      defMessage
        & #volumeId .~ handle
        & #publishContext .~ volume.published
        & #stagingTargetPath .~ T.pack (privateStage service handle)
        & #targetPath .~ T.pack path
        & #volumeCapability .~ capability volume (request ^. #volumeCapability)
        & #readonly .~ readonly
        & #secrets .~ (request ^. #secrets)
        & #volumeContext .~ (facts <> volume.attributes)
    -- Kubelet cannot change owners through the mapped mount. It stops waiting
    -- after two minutes, but a long walk must not start over each time.
    forM_ claim.group $ \(gid, mismatch) ->
      unless (maybe False (.grouped) before) . uninterruptibleMask_ $ do
        applyGroup path gid mismatch
        update service target (\g -> g {grouped = True})
    settled <- settle service worker namespace target
    unless settled (await service target)

grantOf :: Service -> Target -> IO (Maybe Grant)
grantOf service target = M.lookup target . (.grants) <$> readTVarIO service.records

update :: Service -> Target -> (Grant -> Grant) -> IO ()
update service target f = change service $ \r -> r {grants = M.adjust f target r.grants}

-- Kubelet writes a Pod's range before it creates the sandbox and removes it
-- once the Pod's volumes are gone.
assigned :: Worker -> Fd -> Text -> IO (Maybe Assigned)
assigned worker namespace pod = do
  uid <- owner worker
  content <- tryIOError (readWorkerFile namespace uid (T.unpack (T.intercalate "/" [worker.kubelet, "pods", pod, "userns"])))
  case content of
    Left e | isDoesNotExistError e -> pure Nothing
    Left e -> ioError e
    Right "" -> pure Nothing
    Right raw -> either (failure GrpcFailedPrecondition . ("Invalid ID range: " <>) . T.pack) (pure . Just) (eitherDecodeStrict' raw)

current :: Worker -> Grant -> View
current worker grant = case grant.view of
  Just v | v.generation == worker.generation -> v
  _ -> View worker.generation Nothing Nothing []

-- The IDs to map the volume to, reserved in the records before anything is
-- mapped, or nothing while kubelet has yet to assign the Pod's range.
admit :: Service -> Worker -> Fd -> Target -> Grant -> IO (Maybe Slot)
admit service worker namespace target grant
  | not grant.isolated = Just Shared <$ reserve Shared
  | otherwise = do
      range <- assigned worker namespace target.pod
      let found = maybe 0 (.first) range
          slot = Slot found
          offset = found - worker.firstSlot
          exposed =
            fmap (.size) range == Just worker.slotSize
              && offset >= 0
              && offset `mod` worker.slotSize == 0
              && offset `div` worker.slotSize < worker.exposed
              && isJust (hostId worker found worker.slotSize)
          others r = [t | (t, g) <- M.toList r.grants, t.pod /= target.pod, (current worker g).slot == Just slot]
      -- A Pod whose volumes kubelet forgot no longer has its range.
      holders <- others <$> readTVarIO service.records
      gone <- filterM (fmap isNothing . assigned worker namespace . (.pod)) holders
      forM_ gone (hide service worker namespace)
      vacant <- null . others <$> readTVarIO service.records
      case Policy.admit (isJust range) exposed vacant of
        Nothing -> Nothing <$ when (isJust had) (hide service worker namespace target)
        Just True -> Just slot <$ reserve slot
        Just False -> failure GrpcFailedPrecondition (if vacant then "The Pod's ID range is not one of the worker's slots" else "Another Pod still holds a volume in this ID range")
  where
    had = (current worker grant).slot
    -- Kubelet can lose its state and assign a Pod another range.
    reserve slot = do
      when (isJust had && had /= Just slot) (hide service worker namespace target)
      when (had /= Just slot) $ update service target (\g -> g {view = Just (current worker g) {slot = Just slot}})

-- Brings the target in the worker's view to what the records and kubelet
-- call for, from any point at which an earlier attempt stopped. Returns
-- whether the volume is there.
settle :: Service -> Worker -> Fd -> Target -> IO Bool
settle service worker namespace target = do
  slot <- published >>= exclusively True service [Slots] . admit service worker namespace target
  grant <- published
  uid <- owner worker
  let path = pathOf worker target
      view = current worker grant
      source users = Volume (privateTarget service target) users grant.readonly
      note f = update service target $ \g -> g {view = Just (f (current worker g))}
      volumeId new v = v {mounts = new : v.mounts}
      withUsers s action = case s of
        Shared -> withNamespace worker.userNamespace action
        Slot first -> case hostId worker first worker.slotSize of
          Just host -> withIdMap host worker.slotSize action
          Nothing -> failure GrpcInternal "The slot left the worker's range"
  top <- topMount namespace path
  case (slot, top) of
    (Nothing, Nothing) -> False <$ attach namespace path uid Placeholder (\new -> note (\v -> v {placeholder = Just new}))
    (Nothing, Just found) | Just found == view.placeholder -> pure False
    (Just s, Nothing) -> True <$ withUsers s (\users -> attach namespace path uid (source users) (note . volumeId))
    (Just _, Just found) | found `elem` view.mounts -> pure True
    (Just s, Just found) | Just found == view.placeholder -> do
      withUsers s $ \users -> replace namespace path (source users) (note . volumeId)
      detach namespace path found
      note (\v -> v {placeholder = Nothing})
      pure True
    _ -> failure GrpcFailedPrecondition "Another mount covers the volume's target"
  where
    published = grantOf service target >>= maybe (failure GrpcNotFound "The volume is not published") pure

-- Removes every mount of the target from the worker's view.
hide :: Service -> Worker -> Fd -> Target -> IO ()
hide service worker namespace target = do
  grant <- grantOf service target
  forM_ (grant >>= (.view)) $ \view -> do
    when (view.generation == worker.generation) (peel (maybe id (:) view.placeholder view.mounts))
    update service target (\g -> g {view = Nothing})
  where
    path = pathOf worker target
    peel known = do
      top <- topMount namespace path
      forM_ top $ \found -> do
        unless (found `elem` known) $ failure GrpcFailedPrecondition "Another mount covers the volume's target"
        detach namespace path found
        peel known

unpublish :: Service -> (P.NodeUnpublishVolumeRequest -> IO ()) -> P.NodeUnpublishVolumeRequest -> IO ()
unpublish service forward request = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
  target <- targetOf worker (request ^. #targetPath)
  exclusively False service [VolumeKey handle, TargetKey target] $ do
    grant <- grantOf service target
    forM_ grant $ \g -> unless (g.handle == handle) $ failure GrpcInvalidArgument "The target holds another volume"
    withMounts worker $ \namespace -> withdraw service worker namespace forward handle target

withdraw :: Service -> Worker -> Fd -> (P.NodeUnpublishVolumeRequest -> IO ()) -> Text -> Target -> IO ()
withdraw service worker namespace forward handle target = do
  hide service worker namespace target
  -- Without the directory the driver published nothing here in this boot.
  let path = privateTarget service target
  published <- doesDirectoryExist path
  when published . forward $ defMessage & #volumeId .~ handle & #targetPath .~ T.pack path
  -- Fails while the Pod has other volumes here.
  forM_ [takeDirectory path, takeDirectory (takeDirectory path)] $ tryIOError . removeDirectory
  change service $ \r -> r {grants = M.delete target r.grants}

-- Waits for kubelet to assign the Pod's slot. The timeout recovers from a
-- missed event and repeats a failed attempt.
await :: Service -> Target -> IO ()
await service target = do
  now <- round <$> getPOSIXTime
  new <- atomically $ do
    known <- readTVar service.waiting
    writeTVar service.waiting (M.insertWith (\_ old -> old) target now known)
    pure (M.notMember target known)
  when new . void . forkIO $ do
    loop Nothing
    atomically (modifyTVar' service.waiting (M.delete target))
  where
    loop said = do
      event <- newEmptyTMVarIO
      -- Kubelet removes the Pod's directory once its volumes are unpublished.
      result <- trySync (grantOf service target >>= maybe (pure True) (const (watching event)))
      case result of
        Right True -> pure ()
        Right False -> loop Nothing
        Left e -> do
          let message = describe e
          when (said /= Just message) . logLine $ "Volume " ++ T.unpack (label target) ++ " waits: " ++ message
          threadDelay 2000000
          loop (Just message)
    watching event = do
      worker <- currentWorker service.settings
      withMounts worker $ \namespace ->
        withWorkerDirectory namespace (T.unpack (worker.kubelet <> "/pods/" <> target.pod)) $ \directory ->
          -- The volumes of one Pod share a watch, which the first of them ends.
          bracket (addWatch service.inotify [MoveIn, Create, CloseWrite] (BC.pack (fdPath directory)) (const (signal event))) (void . tryIOError . removeWatch) $ \_ -> do
            done <- attempt worker namespace
            unless done $ do
              timer <- registerDelay 5000000
              atomically (takeTMVar event `orElse` (readTVar timer >>= check))
            pure done
    signal event = atomically (void (tryPutTMVar event ()))
    attempt worker namespace = exclusively True service [TargetKey target] $ do
      present <- grantOf service target
      maybe (pure True) (const (settle service worker namespace target)) present

-- A path of kubelet's, as the driver knows it.
translate :: Service -> Worker -> Text -> Text -> IO Text
translate service worker handle path
  | path == stagingPath service worker handle = pure (T.pack (privateStage service handle))
  | otherwise = do
      target <- targetOf worker path
      grant <- grantOf service target
      unless (fmap (.handle) grant == Just handle) $ failure GrpcNotFound "The volume is not published"
      pure (T.pack (privateTarget service target))

stats :: Service -> P.NodeGetVolumeStatsRequest -> IO P.NodeGetVolumeStatsRequest
stats service request = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
  path <- translate service worker handle (request ^. #volumePath)
  pure $ defMessage & #volumeId .~ handle & #volumePath .~ path

expand :: Service -> P.NodeExpandVolumeRequest -> (P.NodeExpandVolumeRequest -> IO a) -> IO a
expand service request forward = do
  worker <- currentWorker service.settings
  let handle = request ^. #volumeId
  path <- translate service worker handle (request ^. #volumePath)
  exclusively False service [VolumeKey handle] $ do
    volume <- withMounts worker $ \namespace -> attached service.api worker namespace handle
    filesystem volume
    known <- readTVarIO service.records
    unless (M.member handle known.stages) $ failure GrpcFailedPrecondition "The volume is not staged"
    forward $
      defMessage
        & #volumeId .~ handle
        & #volumePath .~ path
        & #capacityRange .~ (request ^. #capacityRange)
        & #stagingTargetPath .~ T.pack (privateStage service handle)
        & #volumeCapability .~ capability volume (request ^. #volumeCapability)
        & #secrets .~ (request ^. #secrets)

-- Returns once the description may differ from what the caller has seen, at
-- the latest after a minute. The condition is checked with the watch in place.
awaitChange :: Service -> IO Bool -> IO ()
awaitChange service unchanged = do
  event <- newEmptyTMVarIO
  let directory = takeDirectory service.settings.worker
      name = BC.pack (takeFileName service.settings.worker)
      wake = \case
        MovedIn {filePath} | filePath == name -> atomically (void (tryPutTMVar event ()))
        Deleted {filePath} | filePath == name -> atomically (void (tryPutTMVar event ()))
        _ -> pure ()
  bracket (addWatch service.inotify [MoveIn, Delete] (BC.pack directory) wake) removeWatch $ \_ -> do
    timer <- registerDelay 60000000
    same <- unchanged
    when same $ atomically (takeTMVar event `orElse` (readTVar timer >>= check))

-- The credentials of the staged volumes by handle, each with whether its
-- Secret held others when it was last read, or Nothing before that.
replaced :: Records -> [(Text, Credential, Maybe Bool)]
replaced r = [(handle, c, (/= c.digest) <$> M.lookup c.secret r.secrets) | (handle, c) <- M.toList (M.intersection r.credentials r.stages)]

-- Whether Ceph accepted, when last asked, what the credential's Secret held
-- when it was last read. Without the cluster in the record, the volume is not
-- checked.
keyAccepted :: Records -> Credential -> Bool
keyAccepted r c = case c.cluster of
  Nothing -> True
  Just cluster -> any (\digest -> cluster `elem` M.findWithDefault [] digest r.accepted) (M.lookup c.secret r.secrets)

-- Returns the PersistentVolumes that are staged with credentials that their
-- Secret no longer holds, each with the Pods on the worker that use it.
publishMetrics :: Service -> IO (Map Text [Text])
publishMetrics service = do
  known <- readTVarIO service.records
  waiting <- readTVarIO service.waiting
  let pods = M.fromListWith (<>) [(g.handle, [g.podName]) | g <- M.elems known.grants]
      outdated = M.fromList [(c.volume, sort (M.findWithDefault [] handle pods)) | (handle, c, Just True) <- replaced known]
  Metrics.report service.metrics service.settings.metrics (M.size known.stages) (M.size known.grants) (M.keys outdated) (M.elems waiting)
  pure outdated
