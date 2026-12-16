{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Controller (operate, Verdicts, newVerdicts, Attempts, newAttempts, VolumeClaims, newVolumeClaims, launcher, observe, lockPath, evict, volumeKnown, releaseAbandoned, turnMetrics, publisher, drainRequester) where

import API
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, retry)
import Control.Exception (IOException, bracket_, catch, displayException, throwIO, try)
import Control.Monad (filterM, forM, forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.Aeson.Types (Pair)
import Data.Either (isRight)
import Data.Foldable (for_)
import Data.IORef (IORef, atomicWriteIORef, newIORef, readIORef)
import Data.List (find, partition)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.Log (logLine)
import Isolation (Policy, completed, exempt, injected, isolatedSpec, preview, readPolicy)
import Isolation qualified
import KubeVirt qualified as VM
import Lock qualified
import MAlonzo.Code.ForeignPolicy qualified as Policy
import MAlonzo.Code.Turn qualified as Law
import Metrics (count, gauges)
import Placement (World, accommodate, feasible, observed, relocated, sequential, successive, unplaceable)
import Placement qualified
import Protocol
import Providers qualified
import System.IO.Error (isUserError)
import Text.Read (readMaybe)
import Volumes qualified

-- The lock lives in one pre-provisioned cluster object. The controller
-- cannot create, replace or delete it. A failed writer leaves its intent
-- there, even if its process, machine or mesh registration disappears.
type Replacement = (Text, [Text], Maybe Volumes.Evidence)

data Move = Move Text Text (Maybe Volumes.Evidence) deriving (Generic, FromJSON, ToJSON)

type Sample = (Text, Text, UTCTime, Maybe UTCTime)

data Phase = Cordoning | Available | Posting UTCTime Text (Maybe Replacement) | Pending Text (Maybe Replacement) | Sealed [Sample] | Restoring [Sample] [ProviderProof] | Releasing [Sample] [ProviderProof] deriving (Eq, Generic, FromJSON, ToJSON)

data Daemon = Daemon Text Text Text (Maybe Provider) deriving (Eq, Generic, FromJSON, ToJSON)

data Turn = Turn Ticket ([Daemon], Map.Map Text Volumes.Evidence, [VM.Guest], Providers.Inventory) [Move] Phase deriving (Generic, FromJSON, ToJSON)

lockPath :: Text
lockPath = "/api/v1/namespaces/kube-system/configmaps/idr-worker-drain"

-- Keep all turns in one compare-and-swap domain with Pod replacement.
-- A turn admitted by a serial controller retains its exclusivity across
-- a deployment. A serial controller from before this format fails closed.
data Slot = Slot Turn Double Int deriving (Generic, FromJSON, ToJSON)

data Batch = Batch {format :: Int, turns :: [Slot]} deriving (Generic, FromJSON, ToJSON)

activeTurns :: Value -> IO [Slot]
activeTurns lock = do
  check (alive lock && txt lock ["data", "version"] == "1") "Unknown worker lock version"
  case at lock ["data", "operation"] of
    Null -> pure []
    String raw -> do
      stored <- decodeIO (T.encodeUtf8 raw)
      case fromJSON stored of
        Success (Batch 2 slots) -> do
          let names = [b.nodeName | Slot (Turn t _ _ _) _ _ <- slots, b <- NE.toList t.bindings]
          check (not (null slots) && length names == Set.size (Set.fromList names) && all (\(Slot _ _ n) -> n >= length slots) slots) "Invalid overlapping maintenance turns"
          pure slots
        Success _ -> fail "Unknown maintenance turn format"
        Error _ -> case fromJSON stored of
          Success turn -> do
            let since = fromMaybe 0 (readMaybe (T.unpack (txt lock ["data", "since"])))
            pure [Slot turn since 1]
          Error _ -> fail "Malformed maintenance turn"
    _ -> fail "Malformed worker lock"

-- Resolve the caller's own turn first, including a forgotten one. An
-- unrelated turn blocks admission until its room is no longer provisional.
holderFor :: Server -> Ticket -> Value -> IO (Maybe Turn)
holderFor cfg ticket lock = do
  slots <- activeTurns lock
  let overlaps (Turn t _ _ _) = any (\b -> any ((== b.nodeName) . (.nodeName)) ticket.bindings) t.bindings
      held = [turn | Slot turn _ _ <- slots]
      ownTurn = find overlaps held
      limit = minimum (cfg.maxConcurrentTurns : [cap | Slot _ _ cap <- slots])
      settled (Turn _ _ _ phase) = stopped phase
      room = Law.availableSlot (toInteger limit) (toInteger (length slots)) (isNothing ownTurn) (all settled held)
  pure $ case ownTurn of
    Just t -> Just t
    Nothing | room -> Nothing
    _ -> listToMaybe held

-- Carry unrelated turns through every mutation, including parking,
-- retirement and recovery of an abandoned turn.
changeSlots :: Server -> Value -> Ticket -> Maybe Turn -> IO (Value, [Pair])
changeSlots cfg lock ticket target = do
  previous <- activeTurns lock
  now <- realToFrac <$> getPOSIXTime
  let owned (Slot (Turn t _ _ _) _ _) = t == ticket
      (old, others) = partition owned previous
      entry t = case old of
        [Slot _ started cap] -> Slot t started cap
        _ -> Slot t now cfg.maxConcurrentTurns
      next = maybe others (\t -> entry t : others) target
      payload = case next of
        [] -> Null
        [Slot t _ 1] -> encoded t
        _ -> encoded (Batch 2 next)
      encoded value = String (T.decodeUtf8 (bytes value))
      since = case next of
        [] -> Null
        _ -> String (T.pack (show (minimum [started | Slot _ started _ <- next])))
  pure (payload, ["operation" .= payload, "since" .= since])

releasedKey :: Ticket -> Key
releasedKey t = Key.fromText ("last." <> (NE.head t.bindings).nodeName)

digest :: Ticket -> Text
digest t = T.pack (show (hash (bytes t) :: Digest SHA256))

-- A turn that its stopped workers left to others while their machine is off,
-- with the time since then. Their Nodes stay closed until they take it back.
data Parked = Parked Turn Double deriving (Generic, FromJSON, ToJSON)

parkedKey :: Ticket -> Key
parkedKey t = Key.fromText ("parked." <> (NE.head t.bindings).nodeName)

parkedTurns :: Value -> IO [(Key, Parked)]
parkedTurns lock = case field lock "data" of
  Object o -> forM [(k, raw) | (k, String raw) <- K.toList o, "parked." `T.isPrefixOf` Key.toText k] $ \(k, raw) -> (,) k <$> decodeIO (T.encodeUtf8 raw)
  _ -> pure []

-- Some workers of a parked turn can return or retire before the others. Their
-- share of the turn, and the share of the others if there are any.
divide :: Ticket -> Turn -> Maybe (Turn, Maybe Turn)
divide wanted (Turn t (daemons, proofs, guests, devices) moves phase)
  | wanted == restricted wanted.bindings && all (`elem` t.bindings) wanted.bindings = Just (share wanted.bindings, share <$> NE.nonEmpty (NE.filter (`notElem` wanted.bindings) t.bindings))
  | otherwise = Nothing
  where
    restricted bs = Ticket bs t.operation t.revision t.volumes
    share bs = Turn (restricted bs) ([d | d@(Daemon node _ _ _) <- daemons, node `elem` fmap (.nodeName) bs], proofs, guests, devices) moves phase

-- Phases after the workers had stopped.
stopped :: Phase -> Bool
stopped = \case
  Sealed _ -> True
  Restoring {} -> True
  Releasing {} -> True
  _ -> False

stateOf :: Maybe Turn -> Lock.State
stateOf = maybe Lock.Vacant $ \(Turn _ _ _ phase) -> case phase of
  Cordoning -> Lock.Cordoning
  Available -> Lock.Available
  Posting {} -> Lock.Posting
  Pending {} -> Lock.Pending
  Sealed _ -> Lock.Sealed
  Restoring {} -> Lock.Restoring
  Releasing {} -> Lock.Releasing

-- Whether the workers of the ticket may leave the lock with this turn. The
-- write that follows names the revision of the judged lock, so no other
-- write comes between them.
lawful :: Server -> Action -> Ticket -> Value -> Maybe Turn -> IO ()
lawful cfg action ticket lock next = do
  before <- holderFor cfg ticket lock
  let same = maybe True (\(Turn t _ _ _) -> t == ticket)
      own = Policy.owns (same before) (same next) (isJust before) (txt lock ["data", "replacement"] /= "")
  check (Law.write own (stateOf before) (stateOf next) action) "Unlawful change of the maintenance turn"

cas :: Server -> Action -> Ticket -> Value -> Maybe Turn -> IO (Maybe Value)
cas cfg action ticket lock turn = do
  lawful cfg action ticket lock turn
  (op, fields) <- changeSlots cfg lock ticket turn
  let receipt = [releasedKey ticket .= digest ticket | isNothing turn]
  (status, new) <- patch cfg lockPath lock [] ["data" .= object (fields ++ receipt)]
  if status == 409
    then pure Nothing
    else do
      check (status == 200 && alive new && meta new "uid" == meta lock "uid" && at new ["data", "operation"] == op) "Worker lock update failed"
      pure (Just new)

-- Fail closed on a lost controller, a pinned replacement, unknown local
-- storage, or a template which never declared its scratch data disposable.
drainKey :: Text
drainKey = "idr.io/worker-maintenance"

taints :: Value -> IO [Value]
taints node = case at node ["spec", "taints"] of
  Null -> pure []
  ts -> list ts

daemon :: Server -> Value -> Maybe Daemon
daemon cfg p = case fromJSON @[Value] (at p ["metadata", "ownerReferences"]) of
  Success [o] | txt o ["kind"] == "DaemonSet" -> Just (Daemon (scheduled p) (txt o ["uid"]) (meta p "uid") (Providers.profile cfg p))
  _ -> Nothing

-- A launcher stays protected even after orphaning and adoption by an
-- otherwise eligible replica controller.
launcher :: Value -> Bool
launcher pod =
  txt pod ["metadata", "labels", "kubevirt.io"] == "virt-launcher"
    || at pod ["metadata", "labels", "kubevirt.io/created-by"] /= Null
    || at pod ["metadata", "annotations", "kubevirt.io/domain"] /= Null

-- Volumes whose contents survive the Pod, or that the worker provides
-- anew. An emptyDir additionally needs the application's approval. Host
-- paths are known for a DaemonSet whose paths the caller has verified.
volumeKnown :: Server -> Value -> Bool -> Bool -> Value -> Bool
volumeKnown _ _ _ _ v | not (isObject v) = False
  where
    isObject (Object _) = True
    isObject _ = False
volumeKnown cfg pod daemonSet trustedPaths v
  | Volumes.ephemeralCSI cfg.ephemeralDrivers pod v = True
  | otherwise = case v of
      Object o -> case K.keys (K.delete "name" o) of
        ["hostPath"] -> daemonSet && trustedPaths
        ["persistentVolumeClaim"] -> not daemonSet && not (Map.null cfg.storageClasses)
        [k] -> k `elem` ["emptyDir", "configMap", "secret", "projected", "downwardAPI", "image"]
        _ -> False
      _ -> False

-- A refusal of any Pod comes before the first reason to wait, which would
-- otherwise hide it until the worker's deadline.
verifyPods :: (Value -> IO a) -> [Value] -> IO ()
verifyPods verify pods = do
  waits <- forM pods $ \p -> (Nothing <$ verify p) `catch` \(Transient why) -> pure (Just why)
  forM_ (listToMaybe (catMaybes waits)) transient

-- The verdicts on the Pods of the last scope, by the Pod's revision:
-- acceptance or the reason to wait, with the monotonic time of the
-- judgement. A refusal ends the turn.
newtype Verdicts = Verdicts (IORef (Text, Map.Map (Text, Text) (Double, Maybe String)))

newVerdicts :: IO Verdicts
newVerdicts = Verdicts <$> newIORef ("", Map.empty)

-- As verifyPods. A Pod that has not changed keeps its verdict for a minute
-- while the scope stays, also while a worker asks again for a turn. The
-- Pod's controller can change meanwhile, so the Pod that leaves next is
-- checked again before its eviction. A DaemonSet's Pod is judged with the
-- worker's other Pods, so always anew.
judgePods :: Verdicts -> Text -> (Value -> IO a) -> [Value] -> IO ()
judgePods (Verdicts ref) scope verify pods = do
  now <- getMonotonicTime
  (known, before) <- readIORef ref
  let cached = if known == scope then Map.filter ((> now - 60) . fst) before else Map.empty
      key p = (meta p "uid", meta p "resourceVersion")
      judged p = (Nothing <$ verify p) `catch` \(Transient why) -> pure (Just why)
  found <- forM pods $ \p ->
    if finished p || daemonOwner p /= ""
      then (,) Nothing <$> judged p
      else case Map.lookup (key p) cached of
        Just entry -> pure (Just (key p, entry), snd entry)
        Nothing -> (\verdict -> (Just (key p, (now, verdict)), verdict)) <$> judged p
  atomicWriteIORef ref (scope, Map.fromList (mapMaybe fst found))
  forM_ (listToMaybe (mapMaybe snd found)) transient

-- The operations whose Begin is running. A worker repeats a Begin whose
-- answer it lost, while the first can still run. The repeat waits for it,
-- and then finds the turn that the first took.
newtype Attempts = Attempts (TVar (Set.Set Text))

newAttempts :: IO Attempts
newAttempts = Attempts <$> newTVarIO Set.empty

serially :: Attempts -> Text -> IO a -> IO a
serially (Attempts running) key = bracket_ enter (atomically (modifyTVar' running (Set.delete key)))
  where
    enter = atomically $ do
      busy <- Set.member key <$> readTVar running
      if busy then retry else modifyTVar' running (Set.insert key)

-- The claims bound to the volumes of the last turn to stage volumes again,
-- with its ticket. A claim in use can only be deleted once its Pods are
-- gone, so they hold for the whole turn.
newtype VolumeClaims = VolumeClaims (IORef (Maybe (Ticket, [(Text, Text)])))

newVolumeClaims :: IO VolumeClaims
newVolumeClaims = VolumeClaims <$> newIORef Nothing

-- Nothing of a finished Pod runs any more, and the Eviction API skips
-- disruption budgets for it. Its owner keeps its own record, as a Job does.
finished :: Value -> Bool
finished p = txt p ["status", "phase"] `elem` ["Succeeded", "Failed"]

-- With the residents of the turn's workers, the Pod is about to leave, and
-- the other Pods of its DaemonSet on its worker are checked too.
-- Return the Deployment, if any, from the same read that verified the
-- ReplicaSet immediately before eviction.
verifyPod :: Server -> Maybe Policy -> Bool -> Bool -> Maybe [Value] -> Value -> IO (Maybe Text)
verifyPod cfg isolation shared handover residents pod = do
  let ns = meta pod "namespace"
      name = meta pod "name"
      reject why = fail (T.unpack (ns <> "/" <> name) ++ ": " ++ why)
      disposable v = txt v ["metadata", "annotations", "idr.io/disposable-empty-dir"] == "true"
      notMirror =
        at pod ["metadata", "annotations", "kubernetes.io/config.mirror"] == Null
          && txt pod ["metadata", "annotations", "kubernetes.io/config.source"] `elem` ["", "api"]
      guest = VM.launcher pod && not (finished pod)
  unless (validName ns && validName name && notMirror) (reject "static or unverifiable Pod")
  when (at pod ["metadata", "deletionTimestamp"] /= Null) (transient ("Waiting for Pod " ++ T.unpack (ns <> "/" <> name) ++ " to terminate"))
  when (launcher pod && not guest) (reject "Move or stop the VM through KubeVirt before maintenance")
  unless (alive pod && (finished pod || txt pod ["status", "phase"] `elem` ["Running", "Pending"])) (reject "unverifiable Pod")
  if
    | guest -> Nothing <$ verifyGuest cfg isolation handover pod reject disposable
    | finished pod -> pure Nothing
    | otherwise -> verifyLive cfg isolation shared handover residents pod reject disposable

-- The launcher of a guest that KubeVirt starts again on another worker.
-- KubeVirt's controller creates the next launcher from the VirtualMachine,
-- which admission lets share the worker's users, as for its first.
verifyGuest :: Server -> Maybe Policy -> Bool -> Value -> (forall a. String -> IO a) -> (Value -> Bool) -> IO ()
verifyGuest cfg isolation handover pod reject disposable = do
  (vm, vmi) <- about (meta pod "namespace" <> "/" <> meta pod "name") (VM.restartable cfg pod)
  volumes <- Providers.optional (at pod ["spec", "volumes"])
  let template = at vm ["spec", "template"]
  when (any (\p -> Isolation.standing p pod == Isolation.Withdrawn) isolation) (reject "the guest namespaces no longer admit its next launcher")
  when handover $ forM_ [pod, template] $ \v ->
    check (at v ["spec", "affinity", "podAntiAffinity", "requiredDuringSchedulingIgnoredDuringExecution"] `elem` [Null, Array mempty]) "Cannot prove handover with required Pod anti-affinity"
  -- Placement judges the launcher in place of its successor.
  when (any ((/= Null) . flip field "persistentVolumeClaim") volumes && VM.awaitsRestart vm) (reject "the VirtualMachine has changes that await a restart")
  -- volumeProofs judges the claims, once it is known which guests stay on
  -- their worker.
  let known v = field v "persistentVolumeClaim" /= Null || volumeKnown cfg pod False False v
  unless (Policy.evict True (all known volumes) (any ((/= Null) . flip field "emptyDir") volumes) (all disposable [pod, vmi, template])) (reject "unsafe volume or emptyDir without explicit opt-in")

verifyLive :: Server -> Maybe Policy -> Bool -> Bool -> Maybe [Value] -> Value -> (forall a. String -> IO a) -> (Value -> Bool) -> IO (Maybe Text)
verifyLive cfg isolation shared handover residents pod reject disposable = do
  let ns = meta pod "namespace"
      called = T.unpack (ns <> "/" <> meta pod "name")
  owners <- case at pod ["metadata", "ownerReferences"] of
    Null -> pure []
    refs -> list refs
  owner <- case owners of
    [o] | field o "controller" == Bool True && validName (txt o ["name"]) -> pure o
    -- The drain asks the publisher of a current IDR declaration to create
    -- the Pod again, as for a replacement.
    [] -> do
      offer <- publisher cfg ns (meta pod "name") (meta pod "uid")
      when (isNothing offer) (reject "standalone Pod that no current IDR declaration owns")
      when (offer == Just False) (transient ("Waiting for the publisher of standalone Pod " ++ called ++ " to run"))
      (code, reply) <- api cfg "POST" (replacementsPath ns <> "?dryRun=All") (successorRequest pod)
      -- An attempt that did not evict the Pod leaves its request, until a
      -- pass of the replacements between turns removes it.
      earlier <-
        if code == 409
          then (\(found, request) -> found == 200 && ownRequest pod request) <$> api cfg "GET" (successorPath pod) Null
          else pure False
      unless (code `elem` [200, 201] || earlier) (reject ("cannot ask the publisher for its successor: HTTP " ++ show code ++ " " ++ T.unpack (txt reply ["message"])))
      pure Null
    _ -> reject "no unique managing controller"
  let name = txt owner ["name"]
      version = txt owner ["apiVersion"]
      apps plural = "/apis/apps/v1/namespaces/" <> ns <> "/" <> plural <> "/" <> name
      daemonSet = version == "apps/v1" && txt owner ["kind"] == "DaemonSet"
      -- Bootstrap's customOwners vouch that these recreate evicted Pods.
      custom = [r | owner /= Null, version `notElem` ["apps/v1", "batch/v1"], Just p <- [isolation], (g, r, k) <- Map.findWithDefault [] ns p.owners, g == fst (T.breakOn "/" version), k == txt owner ["kind"]]
  path <- case (version, txt owner ["kind"]) of
    _ | owner == Null -> pure Nothing
    ("apps/v1", "ReplicaSet") -> pure (Just (apps "replicasets"))
    ("apps/v1", "StatefulSet") -> pure (Just (apps "statefulsets"))
    ("apps/v1", "DaemonSet") -> pure (Just (apps "daemonsets"))
    -- Evicting the Pod would repeat the Job's work.
    ("batch/v1", "Job") -> transient ("Waiting for the Pod " ++ called ++ " of Job " ++ T.unpack name ++ " to finish")
    _ | [resource] <- custom -> pure (Just ("/apis/" <> version <> "/namespaces/" <> ns <> "/" <> resource <> "/" <> name))
    _ -> reject "unsupported controller"
  manager <- flip (maybe (pure Null)) path $ \p -> do
    (code, v) <- api cfg "GET" p Null
    conclusive p code
    check (code == 200 || code == 404 && txt v ["details", "name"] == name) ("GET " ++ T.unpack p ++ " failed with " ++ show code)
    pure (if code == 200 then v else Null)
  let generic = not (null custom) || owner == Null
      -- No generic way leads to the template of a custom kind. The
      -- publisher creates a standalone Pod again as it is.
      template = if generic then pod else at manager ["spec", "template"]
      complete = if generic then pod else completed manager
      replicated = case at manager ["spec", "replicas"] of
        Number n -> n > 0
        _ -> False
      managed = owner == Null || alive manager && meta manager "uid" == txt owner ["uid"] && (if generic then txt manager ["kind"] == txt owner ["kind"] else at template ["spec", "nodeName"] == Null && replicated)
      -- Its controller deletes the Pod, or the garbage collector does once
      -- that is gone, also when another has taken its name.
      leaving =
        owner /= Null
          && (meta manager "uid" /= txt owner ["uid"] || at manager ["metadata", "deletionTimestamp"] /= Null || not generic && at manager ["spec", "replicas"] == Number 0)
      provider = if daemonSet then Providers.profile cfg pod else Nothing
      declared = if daemonSet then Map.findWithDefault Map.empty (ns <> "/" <> name) cfg.managedDaemonSets else Map.empty
  when leaving (transient ("Waiting for " ++ T.unpack (txt owner ["kind"] <> " " <> name) ++ " to remove Pod " ++ called))
  when daemonSet $ do
    for_ provider $ \p -> do
      Providers.verify p template template
      Providers.verify p template pod `catch` \e -> do
        let replaced = txt pod ["metadata", "labels", "pod-template-generation"] /= txt manager ["metadata", "annotations", "deprecated.daemonset.template.generation"]
        when replaced (transient ("Waiting for the rollout of DaemonSet " ++ T.unpack (ns <> "/" <> name) ++ " to replace Pod " ++ called))
        throwIO (e :: IOException)
    -- The administrator vouches for what the DaemonSet leaves in these paths.
    when (isNothing provider && not (Map.null declared)) $ forM_ [template, pod] $ \v -> do
      vs <- Providers.optional (at v ["spec", "volumes"])
      unless (Providers.exactPaths declared vs) (reject "host paths differ from those in managedDaemonSets")
    let opted v = txt v ["metadata", "annotations", "idr.io/daemon-maintenance"] == "true"
        trusted = Map.member (ns <> "/" <> name) cfg.managedDaemonSets
    unless (alive manager && meta manager "uid" == txt owner ["uid"] && (not trusted || opted pod && opted template) && at template ["spec", "nodeName"] == Null) (reject "Unverified DaemonSet or missing application approval")
    forM_ [template, pod] $ \v -> do
      ts <- case at v ["spec", "tolerations"] of
        Null -> pure []
        values -> list values
      let covers t = txt t ["effect"] `elem` ["", "NoSchedule"] && txt t ["key"] `elem` ["", drainKey]
      when (any covers ts) (reject "DaemonSet tolerates maintenance")
  volumes <- case at pod ["spec", "volumes"] of
    Null -> pure []
    vs -> list vs
  let knownFor source = volumeKnown cfg source daemonSet (isJust provider || not (Map.null declared))
      known = knownFor pod
      local = any ((/= Null) . flip field "emptyDir") volumes
  -- A required hostname separation can leave no legal host while the
  -- source is cordoned.
  when (handover && not daemonSet) $ forM_ [pod, template] $ \v ->
    check (at v ["spec", "affinity", "podAntiAffinity", "requiredDuringSchedulingIgnoredDuringExecution"] `elem` [Null, Array mempty]) "Cannot prove handover with required Pod anti-affinity"
  let sharedApp = shared && not daemonSet
      -- Placement judges the admitted Pod in place of its successor.
      outdated = (sharedApp || any ((/= Null) . flip field "persistentVolumeClaim") volumes) && not (successive template pod)
      revision = txt manager ["status", "updateRevision"]
      rolling =
        txt manager ["kind"] == "StatefulSet"
          && txt manager ["spec", "updateStrategy", "type"] == "RollingUpdate"
          && at manager ["spec", "updateStrategy", "rollingUpdate", "partition"] `elem` [Null, Number 0]
          && (at manager ["metadata", "generation"] /= at manager ["status", "observedGeneration"] || revision `notElem` ["", txt pod ["metadata", "labels", "controller-revision-hash"]])
  when (outdated && not rolling) (reject "the live template differs from the admitted Pod in placement or requests")
  when (sharedApp || daemonSet) $ do
    case at template ["spec", "volumes"] of
      Null -> pure ()
      vs -> do
        sources <- list vs
        check (all (knownFor template) sources) "Unverified template volume source"
        when (daemonSet && not (disposable template) && any ((/= Null) . flip field "emptyDir") sources) (reject "DaemonSet template has an emptyDir without explicit opt-in")
  -- Admission would refuse the successor, and leave the application short
  -- of a replica for longer than the maintenance.
  when (not daemonSet && not (isolatedSpec pod) && any (\p -> p.phase == Isolation.Enforced && not (exempt p pod)) isolation) $
    preview cfg isolation pod complete >>= either (reject . ("admission rejects its successor: " ++) . T.unpack) (const (pure ()))
  unless (Policy.evict (managed || daemonSet) (all known volumes) local (disposable pod && disposable template)) (reject "unsafe controller, volume or emptyDir without explicit opt-in")
  -- After the refusals, which a rollout must not hide.
  when outdated (transient ("Waiting for the rollout of StatefulSet " ++ T.unpack name ++ " to replace Pod " ++ called))
  when daemonSet $ do
    unless (at manager ["metadata", "generation"] == at manager ["status", "observedGeneration"]) (transient "Waiting for the DaemonSet controller to observe its update")
    -- Only the worker's own Pods count. Those of the current template can
    -- wait for this worker's switch, as for an image that the switch brings
    -- along. Besides them, the worker keeps one Ready Pod during a rollout.
    -- Its generation can lag any number of templates: a reverted template
    -- makes old Pods current again, and an update can wait for workers that
    -- isolate Pods. A provider keeps its one Pod Ready: even a cancelled
    -- drain returns it only with a proof, which needs a Ready Pod.
    for_ residents $ \xs -> do
      let latest = txt manager ["metadata", "annotations", "deprecated.daemonset.template.generation"]
          updated p = isNothing (Providers.profile cfg pod) && latest /= "" && txt p ["metadata", "labels", "pod-template-generation"] == latest
          others = [p | p <- xs, daemonOwner p == meta manager "uid", scheduled p == scheduled pod, alive p, not (finished p), not (updated p)]
      unless (length others <= 1 && all condition others) $
        transient ("Waiting for the ready Pod of DaemonSet " ++ T.unpack (ns <> "/" <> name) ++ " on " ++ T.unpack (scheduled pod))
  pure (deployment manager)

daemonOwner :: Value -> Text
daemonOwner p = case fromJSON @[Value] (at p ["metadata", "ownerReferences"]) of
  Success [o] | txt o ["kind"] == "DaemonSet" -> txt o ["uid"]
  _ -> ""

-- Pods of the same DaemonSet on the same worker.
sameSet :: Daemon -> Daemon -> Bool
sameSet (Daemon a u _ p) (Daemon b v _ q) = a == b && u == v && p == q

-- The present Pods take the place of the planned ones of their DaemonSet.
replan :: [Daemon] -> [Daemon] -> [Daemon]
replan present planned = present ++ [d | d <- planned, not (any (sameSet d) present)]

-- A DaemonSet's Pod for one of these Nodes, which lack nothing but the
-- label for isolated Pods.
awaitsLabel :: [Text] -> Value -> Bool
awaitsLabel missing p = scheduled p == "" && at p ["spec", "nodeSelector", Key.fromText (capabilityLabel userNamespaces)] == String "v1" && any (`elem` missing) destined
  where
    elements v = case v of Array xs -> foldr (:) [] xs; _ -> []
    destined =
      [ name
      | t <- elements (at p ["spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms"]),
        f <- elements (field t "matchFields"),
        txt f ["key"] == "metadata.name",
        String name <- elements (field f "values")
      ]

marker :: Value -> Value
marker node = at node ["metadata", "annotations", "idr.io/draining"]

-- What the registrar waits for before it retires a worker that runs.
retiredKey :: Key
retiredKey = "idr.io/retired"

cordoned :: Value -> Bool
cordoned node = at node ["spec", "unschedulable"] == Bool True

-- The machine of a worker, as the worker proves it. A shared turn needs it
-- on every Node, so a seal keeps it.
hostCapability :: Text
hostCapability = "host"

host :: Value -> Text
host n = txt n ["metadata", "labels", Key.fromText (capabilityLabel hostCapability)]

-- A Deployment keeps its identity across ReplicaSets. Names and labels
-- alone would also match a Deployment deleted and recreated during a drain.
deployment :: Value -> Maybe Text
deployment rs
  | txt rs ["kind"] == "ReplicaSet",
    txt rs ["apiVersion"] == "apps/v1",
    alive rs,
    Success refs <- fromJSON @[Value] (at rs ["metadata", "ownerReferences"]),
    [d] <- filter ((== Bool True) . flip field "controller") refs,
    txt d ["apiVersion"] == "apps/v1",
    txt d ["kind"] == "Deployment",
    validName (txt d ["name"]),
    txt d ["uid"] /= "",
    not (T.any (== '/') (txt d ["uid"])) =
      Just (T.intercalate "/" ["deployment", meta rs "namespace", txt d ["name"], txt d ["uid"]])
  | otherwise = Nothing

-- A StatefulSet replaces the same member, even across revisions. Its
-- other ordinals can be replaced by the rollout at the same time.
lineage :: Value -> Text
lineage p
  | VM.launcher p = "vm/" <> meta p "namespace" <> "/" <> txt p ["metadata", "annotations", "kubevirt.io/domain"]
  | at p ["metadata", "ownerReferences"] `elem` [Null, Array mempty] = "pod/" <> meta p "namespace" <> "/" <> meta p "name"
  | Just ref <- managing p,
    txt ref ["kind"] /= "DaemonSet" =
      if appKind "StatefulSet" ref then "stateful/" <> txt ref ["uid"] <> "/" <> meta p "name" else txt ref ["uid"]
  | otherwise = ""

managing :: Value -> Maybe Value
managing p = case fromJSON @[Value] (at p ["metadata", "ownerReferences"]) of
  Success [o] | field o "controller" == Bool True && validName (txt o ["name"]) && txt o ["uid"] /= "" && not (T.any (== '/') (txt o ["uid"])) -> Just o
  _ -> Nothing

appKind :: Text -> Value -> Bool
appKind kind ref = txt ref ["apiVersion"] == "apps/v1" && txt ref ["kind"] == kind

-- Exclude Pods of *all* revisions already present at the eviction. Keeping
-- the namespace's UIDs avoids reading every ReplicaSet to classify them.
inScope :: Text -> Value -> Bool
inScope controller p = case T.splitOn "/" controller of
  ["deployment", ns, _, _] -> meta p "namespace" == ns
  _ -> lineage p == controller

-- Only a new, Ready candidate needs a read of its ReplicaSet. It may
-- have disappeared or changed owners in the meantime.
matchingRevision :: Server -> Text -> Value -> IO (Maybe Value)
matchingRevision cfg controller p
  | "deployment/" `T.isPrefixOf` controller,
    Just ref <- managing p,
    appKind "ReplicaSet" ref = do
      let name = txt ref ["name"]
          path = "/apis/apps/v1/namespaces/" <> meta p "namespace" <> "/replicasets/" <> name
      (code, rs) <- api cfg "GET" path Null
      conclusive path code
      check (code == 200 || code == 404 && txt rs ["details", "name"] == name) ("Cannot read ReplicaSet " ++ T.unpack name)
      pure (if code == 200 && meta rs "uid" == txt ref ["uid"] && deployment rs == Just controller then Just rs else Nothing)
  | otherwise = pure Nothing

-- The namespace and name of a standalone Pod's lineage.
standaloneOf :: Text -> Maybe (Text, Text)
standaloneOf controller = case T.splitOn "/" controller of
  ["pod", ns, name] -> Just (ns, name)
  _ -> Nothing

drainRequester :: Text
drainRequester = "drain"

replacementsPath :: Text -> Text
replacementsPath ns = "/apis/idr.io/v1/namespaces/" <> ns <> "/podreplacements"

-- The publisher of a standalone Pod creates it again once the Pod is gone and
-- a request for its replacement says so.
successorRequest :: Value -> Value
successorRequest p =
  object
    [ "apiVersion" .= String "idr.io/v1",
      "kind" .= String "PodReplacement",
      "metadata" .= object ["name" .= ("drain-" <> meta p "uid"), "namespace" .= meta p "namespace"],
      "spec" .= object ["pod" .= object ["name" .= meta p "name", "uid" .= meta p "uid"], "requester" .= drainRequester, "mode" .= String "Replace"]
    ]

successorPath :: Value -> Text
successorPath p = replacementsPath (meta p "namespace") <> "/drain-" <> meta p "uid"

ownRequest :: Value -> Value -> Bool
ownRequest p request = at request ["spec", "pod"] == at (successorRequest p) ["spec", "pod"] && txt request ["spec", "requester"] == drainRequester

-- Whether a publisher offers exactly this Pod, and still renews its offer.
publisher :: Server -> Text -> Text -> Text -> IO (Maybe Bool)
publisher cfg ns name uid = do
  -- Only declarative namespaces let this controller read the Lease.
  (code, v) <- api cfg "GET" ("/apis/coordination.k8s.io/v1/namespaces/" <> ns <> "/leases/idr-publisher") Null
  check (code `elem` [200, 403, 404]) ("Cannot read the publisher's Lease: HTTP " ++ show code)
  now <- getCurrentTime
  let named = case decodeStrict' (T.encodeUtf8 (txt v ["metadata", "annotations", "idr.io/pods"])) of
        Just owned -> at owned [Key.fromText name] == String uid
        _ -> False
      renewing = case (fromJSON (at v ["spec", "renewTime"]), at v ["spec", "leaseDurationSeconds"]) of
        (Success renewed, Number seconds) -> diffUTCTime now renewed < realToFrac seconds
        _ -> False
  pure (if code == 200 && named then Just renewing else Nothing)

-- The admitted Pod stands for its successor, to which admission also adds
-- the label for isolated Pods once isolation is enforced.
successorOf :: Maybe Policy -> Value -> Value
successorOf isolation x = case x of
  Object o | Object spec <- field x "spec" -> Object (K.insert "spec" (Object (K.insert "nodeSelector" (Object (K.union (selectorOf spec) (injected isolation x Null))) spec)) o)
  _ -> x
  where
    selectorOf spec = case K.lookup "nodeSelector" spec of
      Just (Object labels) -> labels
      _ -> K.empty

untainted :: Value -> Bool
untainted n = at n ["spec", "taints"] == Null

-- The open workers on other machines, without taints.
outside :: Server -> [Value] -> IO World
outside cfg group = do
  let labels = map host group
  case labels of
    h : rest | h /= "" && all (== h) rest -> pure ()
    _ -> fail "Shared operation requires trusted host labels"
  world <- openWhere cfg (\n -> host n `notElem` labels && untainted n)
  check (all ((/= "") . host) world.known) "Missing protected host label"
  forM_ group $ \n ->
    check (any (\v -> meta v "uid" == meta n "uid" && host v == host n) world.known) "Changing host placement"
  pure world

readLease :: Server -> Value -> IO (Maybe Value)
readLease cfg node = do
  let name = meta node "name"
  check (validName name) "Invalid node name"
  (code, l) <- api cfg "GET" ("/apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases/" <> name) Null
  if code == 404 && txt l ["details", "name"] == name
    then pure Nothing
    else do
      check (code == 200) ("Cannot read kubelet Lease: HTTP " ++ show code)
      Just <$> ownLease node l

ownLease :: Value -> Value -> IO Value
ownLease node l = do
  refs <- list (at l ["metadata", "ownerReferences"])
  check (alive l && txt l ["spec", "holderIdentity"] == meta node "name" && any (\o -> txt o ["kind"] == "Node" && txt o ["uid"] == meta node "uid") refs) "Invalid kubelet lease"
  pure l

liveLease :: Server -> Value -> IO Value
liveLease cfg node = readLease cfg node >>= maybe (fail "Missing kubelet Lease") pure

recent :: Value -> IO Bool
recent l = do
  now <- getCurrentTime
  case (fromJSON (at l ["spec", "renewTime"]), at l ["spec", "leaseDurationSeconds"]) of
    (Success then', Number duration) | duration > 0 -> do
      let age = diffUTCTime now then'
      pure (age >= -5 && age < min 40 (realToFrac duration))
    _ -> fail "Invalid kubelet Lease renewal"

fresh :: [Text] -> Value -> IO ()
fresh previous l = do
  ok <- recent l
  check (ok && txt l ["spec", "renewTime"] `notElem` previous) "Waiting for a fresh kubelet lease"

-- An observation that one request reads at most once, and only if needed.
once :: IO a -> IO (IO a)
once observation = do
  memo <- newIORef Nothing
  pure $ readIORef memo >>= maybe (observation >>= \x -> x <$ atomicWriteIORef memo (Just x)) pure

-- Nodes that accept Pods now, except the named ones.
observe :: Server -> [Text] -> IO World
observe cfg excluded = openWhere cfg (\n -> meta n "name" `notElem` excluded)

-- Nodes that accept Pods now and that the caller wants.
openWhere :: Server -> (Value -> Bool) -> IO World
openWhere cfg wanted = do
  nodes <- get cfg "/api/v1/nodes" >>= items "NodeList"
  allPods <- get cfg "/api/v1/pods" >>= items "PodList"
  leases <- get cfg "/apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases" >>= items "LeaseList"
  let applicants = [n | n <- nodes, alive n, condition n, not (cordoned n), wanted n]
      renewed = Map.fromList [(meta l "name", l) | l <- leases]
      lease n = maybe (fail "Missing kubelet Lease") (ownLease n) (Map.lookup (meta n "name") renewed)
  open <- filterM (\n -> isRight <$> try @IOException (lease n >>= fresh [])) applicants
  pure (observed open nodes allPods)

evict :: Server -> Value -> Text -> IO (Int, Value)
evict cfg p suffix = do
  let ns = meta p "namespace"
      pod = meta p "name"
      path = "/api/v1/namespaces/" <> ns <> "/pods/" <> pod <> "/eviction" <> suffix
      conditions = object ["uid" .= meta p "uid", "resourceVersion" .= meta p "resourceVersion"]
      eviction = object ["apiVersion" .= String "policy/v1", "kind" .= String "Eviction", "metadata" .= object ["name" .= pod, "namespace" .= ns], "deleteOptions" .= object ["preconditions" .= conditions]]
  api cfg "POST" path eviction

-- In a shared turn, the other machines take all of the Pods.
capacity :: Maybe Policy -> IO World -> [Value] -> IO [Value]
capacity isolation surroundings moving = do
  world <- surroundings
  check (not (null world.nodes)) "Insufficient verified capacity outside this host"
  either (fail . T.unpack) pure (sequential world (map (successorOf isolation) moving))
  pure world.pods

operate :: Server -> Verdicts -> Attempts -> VolumeClaims -> Request -> IO Reply
operate cfg verdicts attempts volumeClaims req = (if req.action == Begin then serially attempts req.ticket.operation else id) $ do
  (code, lock) <- api cfg "GET" lockPath Null
  -- A worker can enroll before bootstrap has installed the last grants. As a
  -- failure, this would also fail the worker's deployment.
  if code `elem` [403, 404] && req.action `elem` [Admit, Certify, Probe]
    then pure (Waiting "Waiting for bootstrap to install the drain controller's lock and grants")
    else do
      check (code == 200) ("Cannot read the maintenance lock: HTTP " ++ show code)
      perform cfg verdicts volumeClaims req lock `catch` \(Transient why) -> pure (Waiting why)

phaseName :: Phase -> Text
phaseName = \case
  Cordoning -> "cordoning"
  Available -> "draining"
  Posting {} -> "evicting"
  Pending {} -> "evicting"
  Sealed _ -> "stopped"
  Restoring {} -> "restoring"
  Releasing {} -> "releasing"

holderNames :: Ticket -> Text
holderNames t = T.intercalate "," [b.nodeName | b <- NE.toList t.bindings]

-- Each active turn contributes its own sample, including equal phases.
turnMetrics :: Value -> IO [Text]
turnMetrics lock = do
  slots <- activeTurns lock
  parked <- parkedTurns lock
  gauges "idr_kubernetes_drain_parked_since_timestamp_seconds" [([("worker", holderNames t)], from) | (_, Parked (Turn t _ _ _) from) <- parked]
  let phases = [phaseName phase | Slot (Turn _ _ _ phase) _ _ <- slots]
  gauges "idr_kubernetes_drain_turn_held" [([("worker", holderNames t)], 1) | Slot (Turn t _ _ _) _ _ <- slots]
  gauges "idr_kubernetes_drain_turn_phase" [([("phase", name)], amount) | (name, amount) <- Map.toList (Map.fromListWith (+) [(p, 1) | p <- phases])]
  gauges "idr_kubernetes_drain_turn_start_timestamp_seconds" [([], t) | Just t <- [readMaybe @Double (T.unpack (txt lock ["data", "since"]))]]
  pure phases

-- A turn outlives its worker once the worker's Node is gone, as after its
-- retirement. Nothing else can release the turn then, or drop a parked one.
releaseAbandoned :: Server -> Value -> IO ()
releaseAbandoned cfg lock = do
  slots <- activeTurns lock
  forM_ slots $ \(Slot (Turn t (_, _, guests, _) _ _) _ _) -> do
    gone <- and <$> mapM lost (NE.toList t.bindings)
    when gone $ do
      forM_ guests $ \g -> when (g.progress /= VM.Planned) (VM.unlock cfg g)
      (_, fields) <- changeSlots cfg lock t Nothing
      (code, _) <- patch cfg lockPath lock [] ["data" .= object fields]
      check (code `elem` [200, 409]) "Cannot release the turn of a removed worker"
      when (code == 200) $ do
        logLine ("Released the turn of removed Nodes " ++ T.unpack (holderNames t))
        count "idr_kubernetes_drain_turns_total" [("result", "abandoned")] 1
  parked <- parkedTurns lock
  forM_ parked $ \(k, Parked (Turn t _ _ _) _) -> do
    gone <- and <$> mapM lost (NE.toList t.bindings)
    when gone $ do
      (code, _) <- patch cfg lockPath lock [] ["data" .= object [k .= Null]]
      check (code `elem` [200, 409]) "Cannot drop the parked turn of a removed worker"
      when (code == 200) (logLine ("Dropped the parked turn of removed Nodes " ++ T.unpack (holderNames t)))
  where
    lost b = do
      (code, node) <- api cfg "GET" ("/api/v1/nodes/" <> b.nodeName) Null
      pure ((code == 404 && txt node ["details", "name"] == b.nodeName) || (code == 200 && meta node "uid" /= b.nodeUID))

perform :: Server -> Verdicts -> VolumeClaims -> Request -> Value -> IO Reply
perform cfg verdicts (VolumeClaims resolved) req lock = do
  owner <- holder lock
  parked <- parkedTurns lock
  -- A parked turn, with the change that takes it out of the lock. The share
  -- of other workers stays parked, maybe under the same key.
  let mine = listToMaybe [(share, (k .= Null) : [parkedKey t .= record (Parked other from) | Just other@(Turn t _ _ _) <- [others]]) | (k, Parked turn from) <- parked, Just (share, others) <- [divide ticket turn]]
      shares t = any (`elem` NE.toList t.bindings) bindings
      forgotten = listToMaybe [(turn, [k .= Null]) | (k, Parked turn@(Turn t _ _ _) _) <- parked, shares t]
  -- A Pod replacement holds the same turn for its short duration.
  let replacing = txt lock ["data", "replacement"] /= ""
  isolation <- if req.action `elem` [Begin, Step, Withdraw, Confirm, Undo, Restore, Finish, Cancel] then readPolicy cfg else pure Nothing
  case (req.action, owner) of
    (action, _) | action `elem` [Resolve, Restore, Undo, Finish, Cancel, Retire] && txt lock ["data", releasedKey ticket] == digest ticket -> mapM_ liveNode bindings >> pure Done
    (action, Just (Turn t (ds, _, _, devices) _ (Releasing previous expected))) | t == ticket && action `elem` [Resolve, Restore, Undo, Finish, Cancel] -> do
      group <- mapM liveNode bindings
      result <- try @IOException (ready group previous >> restored devices group ds previous)
      case result of
        Left e -> pure (Waiting (displayException e))
        Right actual
          | null actual && null expected -> completeRelease lock
          | action /= Finish -> pure (CheckProviders actual)
          | req.checkedProviders /= Just actual -> pure (Waiting "Provider identities changed during release")
          | actual == expected -> completeRelease lock
          | otherwise -> update lock (Releasing previous actual) >>= completeRelease
    (Certify, _) | [b] <- bindings -> do
      node <- liveNode b
      (labels, decided) <- certified node b
      -- One deployment can introduce a capability on both sides.
      let settled = decided && all (`elem` cfg.capabilities) (Map.keys (claimed b))
      let labelled n = all (\(k, v) -> at n ["metadata", "labels", k] == v) labels
      unless (labelled node) $
        amend node "Capability labels were not confirmed" labelled $
          const (pure (["labels" .= object labels], []))
      pure (if settled then Done else Waiting ("Waiting for capabilities that are undetermined, or not listed on the drain controller: " ++ unwords (map T.unpack (Map.keys (claimed b)))))
    (Admit, Nothing) | [b] <- bindings -> do
      node <- liveNode b
      check (not (cordoned node) && marker node == Null) "Maintenance has closed scheduling"
      live <- readLease cfg node >>= maybe (pure False) recent
      if not (live && condition node)
        then pure (Waiting "Waiting for Node readiness and fresh Lease")
        else do
          ts <- case at node ["spec", "taints"] of
            Null -> pure []
            v -> list v
          let startup t = txt t ["key"] == "idr.io/worker-starting"
              exact t = txt t ["effect"] == "NoSchedule" && field t "value" `elem` [Null, String ""]
          case filter startup ts of
            [] -> pure Done
            [t] | exact t -> do
              (labels, _) <- certified node b
              amend node "Startup taint change was not confirmed" (\new -> not (cordoned new) && all (not . startup) (taintsOf new)) $ \current -> do
                check (not (cordoned current) && marker current == Null) "Maintenance has closed scheduling"
                pure (["labels" .= object labels | not (null labels)], ["spec" .= object ["taints" .= filter (not . startup) (taintsOf current)]])
              pure Done
            _ -> fail "Unrecognized worker startup taint"
    (Admit, Just _) | [_] <- bindings -> pure (Waiting "Drain in progress")
    (Admit, _) -> fail "Worker admission needs a single authorized worker"
    -- A worker asks for a turn only while its machine records none of its
    -- cluster. A turn of its workers is then one that the machine no longer
    -- knows, as after a restore of the cluster's store. The worker ends it.
    (Probe, Just (Turn t _ _ phase)) | shares t -> pure (Stale t (stopped phase))
    (Probe, Nothing)
      | not replacing,
        Just (turn@(Turn t _ _ _), leave) <- forgotten -> do
          taken <- unpark lock turn leave
          pure (if taken then Stale t True else Busy)
    (Probe, Nothing) | not replacing -> do
      _ <- mapM liveNode bindings
      pure (Offer (meta lock "resourceVersion"))
    -- The rollout tick reports a failure.
    (Probe, Just _) -> try @IOException (releaseAbandoned cfg lock) >> pure Busy
    (Probe, _) -> pure Busy
    (Resolve, Nothing) | meta lock "resourceVersion" == ticket.revision -> do
      -- Invalidate an outstanding grant before forgetting an attempt.
      (code, new) <- patch cfg lockPath lock [] ["data" .= object ["cancelled" .= ticket.operation]]
      check (code == 200 && meta new "resourceVersion" /= ticket.revision) "Failed to invalidate pending request"
      pure Done
    (Resolve, state) | not (ours state) -> pure Done
    (action, Just (Turn t _ _ Cordoning)) | t == ticket && action `elem` [Begin, Resolve] -> takeTurn lock
    -- Only a turn that its machine forgot is cancelled before its cordon.
    (Cancel, Just (Turn t _ _ Cordoning)) | t == ticket -> takeTurn lock >> pure (Waiting "Cancelling maintenance")
    (action, Just (Turn t _ _ Available)) | t == ticket && action `elem` [Begin, Resolve] -> do
      group <- mapM liveNode bindings
      check (all owns group) "Pending cordon no longer owned"
      pure Held
    (Begin, Nothing) | meta lock "resourceVersion" == ticket.revision && not replacing -> do
      -- A refusal is reported only if nothing has been written.
      pre <- try $ do
        group <- mapM liveNode bindings
        check (all (\n -> not (cordoned n) && marker n == Null) group) "Node already cordoned or reserved"
        forM_ group $ \n -> do
          ts <- taints n
          check (not (any reserved ts)) "Worker has a foreign maintenance taint"
        passing (ready group [])
        residents <- pods
        -- The kubelet unstages a volume without Pods by itself.
        when (isJust ticket.volumes && null residents) (transient "No Pod on the worker uses the volumes to stage again")
        surroundings <- once (elsewhere group)
        (guests, afterGuests) <- VM.preflight cfg (digest ticket) group surroundings (successorOf isolation) residents
        -- A turn to stage volumes again leaves the other guests in place.
        unless scoped (VM.inventory cfg group guests)
        let xs = filter (not . VM.owned guests) residents
            running = filter (not . finished) xs
            ds = mapMaybe (daemon cfg) running
            apps = filter ((== Nothing) . daemon cfg) running
        judged isolation (not (null ds)) (verifyPod cfg isolation multi (not (null ds)) (Just xs)) xs
        sheltered isolation group apps >>= either (fail . T.unpack) pure
        when (not (null ds)) $ check (all ((/= "") . lineage) apps) "Cannot prove application handover before daemon maintenance"
        when multi $ do
          _ <- capacity isolation afterGuests apps
          forM_ xs $ \p -> do
            (code, _) <- evict cfg p "?dryRun=All"
            check (code `elem` [200, 201]) "Disruption budget or admission blocks shared maintenance"
        -- A turn to stage volumes again starts only within the budgets,
        -- rather than hold the cluster's turn while one blocks an eviction.
        when (isJust ticket.volumes) $ forM_ apps $ \p -> do
          (code, _) <- evict cfg p "?dryRun=All"
          when (code == 429) (transient ("The disruption budget of " ++ T.unpack (meta p "namespace" <> "/" <> meta p "name") ++ " does not allow its eviction"))
          check (code `elem` [200, 201]) "Admission blocks moving the Pods of the volumes to stage again"
        proofs <- volumeProofs isolation afterGuests apps =<< confinedGuests isolation afterGuests apps
        devices <- Providers.inventory [(n, p) | Daemon name _ _ (Just p) <- ds, p.kind == "virt-handler", n <- group, meta n "name" == name]
        pure (ds, proofs, guests, devices)
      case pre of
        -- The API gave no answer. The worker asks again.
        Left e | not (isUserError e) -> pure (Waiting (displayException e))
        Left e -> count "idr_kubernetes_drain_turns_total" [("result", "refused")] 1 >> pure (Refused (displayException @IOException e))
        Right ds -> do
          acquired <- commit lock (Just (Turn ticket ds [] Cordoning))
          case acquired of
            Nothing -> pure Busy
            Just granted -> takeTurn granted
    (Begin, _) -> pure Busy
    (Park, _) | isJust mine -> pure Done
    (Reclaim, Just (Turn t _ _ _)) | t == ticket -> pure Held
    (Reclaim, Nothing)
      | not replacing,
        Just (turn, leave) <- mine -> do
          taken <- unpark lock turn leave
          pure (if taken then Held else Waiting "Waiting for the maintenance turn")
    (Reclaim, _) | isJust mine -> pure (Waiting "Waiting for the maintenance turn")
    -- These workers do not return from their shutdown. Another turn can hold
    -- the lock meanwhile.
    (Retire, _) | Just (_, leave) <- mine -> mapM liveNode bindings >>= retire leave
    (_, Just (Turn t plan@(daemons, proofs, guests, devices) moved phase)) | t == ticket -> do
      check (isNothing ticket.volumes || req.action `elem` [Step, Finish, Cancel]) "A turn to stage volumes again only moves their Pods"
      group <- mapM liveNode bindings
      check (all owns group) disowned
      -- Nothing leaves once the workers stop or at a cancel, so a change of
      -- a migrated guest since cannot keep them from returning.
      when (req.action `elem` [Step, Withdraw]) $ do
        unless scoped (VM.inventory cfg group guests)
        when (any VM.complete guests) $ do
          (ns, allPods) <- candidatesFor group
          mapM_ (\g -> VM.validate cfg g ns allPods) (filter VM.complete guests)
      let outstanding = find VM.outstanding guests
      when (req.action `elem` [Step, Withdraw, Confirm] && any ((== VM.Abandoned) . (.progress)) guests) (fail "Cancelled migration cannot authorize maintenance")
      case (req.action, phase) of
        (op, Available)
          | Just g <- outstanding,
            op `elem` [Step, Cancel] -> do
              let save l next = do
                    let updated = [if v == g then next else v | v <- guests]
                    commit l (Just (Turn ticket (daemons, proofs, updated, devices) moved Available)) >>= maybe (fail "Migration changed concurrently") pure
              (ns, allPods) <- candidatesFor group
              let fence = do
                    current <- get cfg lockPath
                    check (meta current "uid" == meta lock "uid" && meta current "resourceVersion" == meta lock "resourceVersion") "Migration reservation expired"
              VM.advance cfg (op == Cancel) g ns allPods lock fence save
        (op, _) | isJust outstanding && op `elem` [Withdraw, Confirm, Restore, Finish] -> fail "Outstanding VM migration"
        -- The worker has seen the kubelet unstage the volumes.
        (Finish, Available) | isJust ticket.volumes -> do
          current <- pods
          check (null current) "Pods of the volumes to stage again arrived during maintenance"
          release lock group []
        (Undo, Sealed _) -> do
          current <- pods
          check (null current) "Unexpected work arrived before rollback"
          pure Empty
        -- The workers have stopped for a shutdown. Other workers can take the
        -- turn while the machine is off, and these take it back to return.
        -- Their Nodes stay closed, and migrated guests are free again.
        (Park, Sealed _) -> do
          lawful cfg req.action ticket lock Nothing
          forM_ guests $ \g -> when (g.progress /= VM.Planned) (VM.unlock cfg g)
          now <- getPOSIXTime
          -- The return needs only the node services, their devices and the
          -- samples of the seal.
          let kept = Parked (Turn ticket (daemons, Map.empty, [], devices) [] phase) (realToFrac now)
          (op, fields) <- changeSlots cfg lock ticket Nothing
          (code, new) <- patch cfg lockPath lock [] ["data" .= object ((parkedKey ticket .= record kept) : fields)]
          check (code == 200 && alive new && at new ["data", "operation"] == op) "Cannot leave the turn of stopped workers"
          logLine ("Parked the turn of stopped workers " ++ T.unpack (holderNames ticket))
          count "idr_kubernetes_drain_turns_total" [("result", "parked")] 1
          pure Done
        (Undo, Restoring _ _) -> do
          current <- pods
          verifyPods (verifyPod cfg isolation multi True Nothing) current
          let existing = mapMaybe (daemon cfg) current
          check (length current == length existing && all (\d -> any (sameSet d) daemons) existing) "Unexpected work during rollback"
          Just _ <- commit lock (Just (Turn ticket (replan existing daemons, proofs, guests, devices) moved Available))
          pure Held
        (Undo, Available) -> do
          current <- pods
          check (all (\p -> finished p || daemon cfg p /= Nothing) current) "Applications must be moved separately"
          step isolation lock group plan False
        (Step, Available) -> step isolation lock group plan False
        (Withdraw, Available) -> step isolation lock group plan True
        (op, Pending uid replacement) | op `elem` [Step, Withdraw, Undo, Cancel] -> do
          current <- pods
          let request = replacement >>= \(controller, _, _) -> standaloneOf controller
              guest = any (\(controller, _, _) -> "vm/" `T.isPrefixOf` controller) replacement
              -- The successor can fail to start elsewhere, as for want of
              -- room, for a declaration that binds a standalone Pod to the
              -- worker, or for a guest that fits no other worker. A cancel
              -- reopens the worker, where it can start. A rollback leaves the
              -- request to the publisher, and the guest to its VirtualMachine,
              -- which starts it again once the worker is open.
              settling = op == Cancel || op == Undo && (isJust request || guest)
          -- Only a declaration that binds the Pod to its worker brings it back.
          unless settling $ forM_ request $ \(ns, name) ->
            check (not (any (\p -> meta p "namespace" == ns && meta p "name" == name && meta p "uid" /= uid) current)) ("The declaration of standalone Pod " ++ T.unpack (ns <> "/" <> name) ++ " binds it to the worker")
          successor <- case replacement of
            Just (controller, before, evidence) | op /= Cancel -> do
              (destinations, candidates) <- replacements group
              let seen = Set.fromList (before ++ [i | Move _ i _ <- moved])
                  findSuccessor [] = pure Nothing
                  findSuccessor (p : ps) = do
                    let freshPod = Set.notMember (meta p "uid") seen
                    rs <- if freshPod then matchingRevision cfg controller p else pure Nothing
                    valid <- if Policy.successor freshPod (lineage p == controller) (isJust rs) then confirms destinations evidence rs p else pure False
                    if valid then pure (Just (Move controller (meta p "uid") evidence)) else findSuccessor ps
              findSuccessor (filter (inScope controller) candidates)
            _ -> pure Nothing
          -- The request has to stay until the successor runs. A pass of the
          -- replacements that began before this turn can still remove it.
          when (isNothing successor && not settling) $ forM_ request $ \(ns, name) ->
            requestSuccessor (object ["metadata" .= object ["namespace" .= ns, "name" .= name, "uid" .= uid]])
          if Policy.settled (all ((/= uid) . flip meta "uid") current) (isJust replacement) (isJust successor) settling
            then do
              Just _ <- commit lock (Just (Turn ticket plan (maybe moved (: moved) successor) Available))
              -- The successor runs, so the publisher's request has served.
              when (isJust successor) $ forM_ request $ \(ns, _) -> do
                (code, _) <- api cfg "DELETE" (replacementsPath ns <> "/drain-" <> uid) (object ["apiVersion" .= String "v1", "kind" .= String "DeleteOptions"])
                check (code `elem` [200, 202, 404]) ("Cannot remove the request for a successor: HTTP " ++ show code)
              -- Cancellation only settles this receipt. Its next request
              -- can release the turn, never advance to the next Pod.
              pure (if op == Cancel then Waiting "Eviction settled, cancelling maintenance" else Held)
            else pure (Waiting "Waiting for Pod termination or a Ready off-worker replacement")
        -- The answer to an eviction got lost. Wait until the request can no
        -- longer arrive, then start over with all checks.
        (op, Posting since uid replacement) | op `elem` [Step, Withdraw, Undo, Cancel] -> do
          current <- pods
          now <- getCurrentTime
          if
            | all (\p -> meta p "uid" /= uid || not (alive p)) current -> update lock (Pending uid replacement) >> pure (if op == Cancel then Waiting "Cancelling maintenance" else Held)
            | diffUTCTime now since < 90 -> pure (Waiting "Waiting for the outcome of an eviction")
            | otherwise -> update lock Available >> pure (Waiting "The eviction has not arrived, checking again")
        (Confirm, Sealed previous) -> do
          -- While no kubelet has run since the seal, as while the workers
          -- reboot, what arrived meanwhile has not started. The seal stands.
          leases <- mapM (\n -> (\l -> (meta n "uid", txt l ["spec", "renewTime"])) <$> liveLease cfg n) group
          if all (`elem` [(uid, renewed) | (uid, renewed, _, _) <- previous]) leases
            then pure Empty
            else do
              current <- pods
              check (null current) "New work arrived during rollback"
              seal lock group
        (Confirm, Available) -> do
          current <- pods
          check (null current) "New work arrived after stopping kubelet"
          when multi $ do
            _ <- capacity isolation (outside cfg group) []
            pure ()
          seal lock group
        (Restore, Sealed previous) -> restore devices lock group daemons previous
        (Restore, Restoring previous _) -> restore devices lock group daemons previous
        (Finish, Sealed previous) | null daemons -> release lock group previous
        (Finish, Restoring previous expected) -> do
          found <- try @IOException (restored devices group daemons previous)
          case found of
            Right actual | expected == actual && (null actual || req.checkedProviders == Just actual) -> release lock group previous
            _ -> pure (Waiting "Waiting for verified DaemonSet replacements")
        (Cancel, Available) -> do
          -- Before their exclusion, no node service has left the workers.
          excluded <- or <$> mapM (fmap (any reserved) . taints) group
          if null daemons || not excluded then release lock group [] else rollbackDaemons devices lock group daemons
        (Cancel, Restoring [] _) -> rollbackDaemons devices lock group daemons
        (Retire, Available) -> do
          lawful cfg req.action ticket lock Nothing
          forM_ guests $ \g -> when (g.progress /= VM.Planned) (VM.unlock cfg g)
          (_, fields) <- changeSlots cfg lock ticket Nothing
          retire fields group
        _ -> fail "Unsettled drain action. Inspect the lock and worker before recovery"
    -- Neither the lock nor the Nodes record the turn any more, as after a
    -- restore of the cluster's store from before it. Its workers stop
    -- draining and return. A retirement needs its mark on the Node.
    (action, _) | action `elem` [Confirm, Restore, Undo, Finish, Cancel, Reclaim] && isNothing mine -> do
      group <- mapM liveNode bindings
      ts <- concat <$> mapM taints group
      check (all ((/= String ticket.operation) . marker) group && taint `notElem` ts) "Worker lost its drain grant"
      logLine ("Ending a maintenance turn of " ++ T.unpack (holderNames ticket) ++ " that the cluster no longer records")
      pure Done
    _ -> fail "Worker lost its drain grant"
  where
    ticket = req.ticket
    holder = holderFor cfg ticket
    commit = cas cfg req.action ticket
    ours (Just (Turn t _ _ _)) = t == ticket
    ours _ = False
    disowned = "Node cordon no longer owned. If someone uncordoned the Node during its maintenance, cordon it again with kubectl cordon"
    reserved t = txt t ["key"] == drainKey
    taint = object ["key" .= drainKey, "effect" .= String "NoSchedule", "value" .= take 48 (show (hash (T.encodeUtf8 ticket.operation) :: Digest SHA256))]
    record value = T.decodeUtf8 (bytes value)
    -- The Node stays closed. Its mark lets the registrar remove it once the
    -- kubelet has stopped, which a running worker does after this reply.
    retire leave group = do
      forM_ group $ \n ->
        amend n "Failed to mark the retired worker" (\new -> owns new && at new ["metadata", "annotations", retiredKey] == String ticket.operation && any reserved (taintsOf new)) $ \current -> do
          check (owns current) disowned
          let ts = taintsOf current
          pure (["annotations" .= object [retiredKey .= ticket.operation]], ["spec" .= object ["taints" .= (if any reserved ts then ts else taint : ts)]])
      (code, _) <- patch cfg lockPath lock [] ["data" .= object (leave ++ [releasedKey ticket .= digest ticket])]
      check (code == 200) "Cannot release the turn of a retired worker"
      logLine ("Retired worker " ++ T.unpack (holderNames ticket))
      count "idr_kubernetes_drain_turns_total" [("result", "retired")] 1
      pure Done
    -- Takes a parked turn back into the lock once no other turn holds it.
    unpark l turn@(Turn t _ _ _) leave = do
      lawful cfg req.action t l (Just turn)
      group <- mapM liveNode (NE.toList t.bindings)
      check (all (\n -> cordoned n && marker n == String t.operation) group) disowned
      (op, fields) <- changeSlots cfg l t (Just turn)
      (code, new) <- patch cfg lockPath l [] ["data" .= object (leave ++ fields)]
      if code == 409
        then pure False
        else do
          check (code == 200 && alive new && meta new "uid" == meta l "uid" && at new ["data", "operation"] == op) "Cannot take back a parked turn"
          pure True
    takeTurn granted = do
      forM_ bindings $ \b -> do
        n <- liveNode b
        unless (owns n) (change 3 True b)
      _ <- update granted Available
      pure Held
    bindings = NE.toList ticket.bindings
    multi = length bindings > 1 || cfg.maxConcurrentTurns > 1
    scoped = isJust ticket.volumes
    owns n = cordoned n && marker n == String ticket.operation
    nodePath b = "/api/v1/nodes/" <> b.nodeName
    liveNode b = do
      node <- get cfg (nodePath b)
      check (alive node && meta node "uid" == b.nodeUID && meta node "name" == b.nodeName) "Worker no longer owns this Node UID"
      pure node
    claimed b = Map.findWithDefault Map.empty b.nodeName req.claims
    -- Labels for a Node patch, and whether every capability is decided.
    -- The kubelet's own report has to agree with the proof.
    certified :: Value -> Binding -> IO ([KeyValuePair], Bool)
    certified node b = do
      handlers <- case at node ["status", "runtimeHandlers"] of
        Null -> pure []
        xs -> list xs
      let reported = or [at h ["features", "userNamespaces"] == Bool True | h <- handlers, txt h ["name"] == ""]
          decide (name, c) = case c of
            Supports v | name /= userNamespaces || (v == "v1" && reported) -> Just (label name .= v)
            Lacks -> Just (label name .= Null)
            _ -> Nothing
          label = Key.fromText . capabilityLabel
          -- A worker that no longer mentions a capability has lost it.
          claims = if Map.member b.nodeName req.claims then Map.union (claimed b) (Map.fromList [(name, Lacks) | name <- cfg.capabilities]) else Map.empty
          known = [(name, decide (name, c)) | (name, c) <- Map.toList claims, name `elem` cfg.capabilities]
      pure (mapMaybe snd known, all (isJust . snd) known)
    taintsOf n = case at n ["spec", "taints"] of
      Array xs -> foldr (:) [] xs
      _ -> []
    -- A kubelet's status update can precede any change of its Node. Read
    -- the Node again then, and derive the change anew.
    amend :: Value -> String -> (Value -> Bool) -> (Value -> IO ([KeyValuePair], [KeyValuePair])) -> IO ()
    amend original why done build = go (5 :: Int) original
      where
        go remaining node = do
          (metadata, updates) <- build node
          (code, new) <- patch cfg ("/api/v1/nodes/" <> meta node "name") node metadata updates
          if code == 409 && remaining > 0
            then do
              latest <- get cfg ("/api/v1/nodes/" <> meta node "name")
              check (alive latest && meta latest "uid" == meta original "uid") "Worker no longer owns this Node UID"
              go (remaining - 1) latest
            else check (code == 200 && meta new "uid" == meta original "uid" && done new) why
    heartbeat :: Value -> IO UTCTime
    heartbeat node = do
      conditions <- list (at node ["status", "conditions"])
      case [field c "lastHeartbeatTime" | c <- conditions, field c "type" == String "Ready"] of
        [stamp] | Success time <- fromJSON stamp -> pure time
        _ -> fail "Unverifiable Node Ready heartbeat"
    seal l group = do
      Just (Turn _ (ds, _, _, _) _ _) <- holder l
      detached <- detachedFrom group ds
      check detached "CSI volumes still attached at seal"
      unless (null ds) $ forM_ group $ \n -> do
        ts <- taints n
        check (filter reserved ts == [taint]) "Missing maintenance taint at seal"
      -- The restarted worker proves its capabilities again.
      forM_ group $ \n -> do
        let proven = [k | name <- cfg.capabilities, name /= hostCapability, let k = Key.fromText (capabilityLabel name), at n ["metadata", "labels", k] /= Null]
        unless (null proven) $ do
          amend n "Failed to withdraw worker capabilities" (\new -> all (\k -> at new ["metadata", "labels", k] == Null) proven) $
            const (pure (["labels" .= object [k .= Null | k <- proven]], []))
      before <-
        mapM
          ( \n -> do
              lease <- liveLease cfg n
              stamp <- heartbeat n
              let beat = case fromJSON (at n ["metadata", "annotations", "kubevirt.io/heartbeat"]) of Success t -> Just t; _ -> Nothing
              pure (meta n "uid", txt lease ["spec", "renewTime"], stamp, beat)
          )
          group
      _ <- update l (Sealed before)
      pure Empty
    ready group previous = do
      check (all condition group) "Node is not Ready"
      forM_ group $ \n -> do
        lease <- liveLease cfg n
        case previous of
          [] -> fresh [] lease
          _ -> case [(renewed, stamp) | (uid, renewed, stamp, _) <- previous, uid == meta n "uid"] of
            [(renewed, stamp)] -> do
              fresh [renewed] lease
              now <- heartbeat n
              check (now > stamp) "Waiting for kubelet to publish Node status after restart"
            _ -> fail "Missing restart evidence for this Node UID"
    pods = fst <$> residentPods
    residentPods = do
      allLocal <- localPods
      history <- filterM (VM.retained cfg) allLocal
      pure (filter (`notElem` history) allLocal, [(scheduled p, meta p "namespace", meta p "name", meta p "uid") | p <- history])
    localPods = do
      xs <-
        fmap concat $
          mapM
            ( \b -> do
                xs <- get cfg ("/api/v1/pods?fieldSelector=spec.nodeName%3D" <> b.nodeName) >>= items "PodList"
                check (all ((== b.nodeName) . scheduled) xs) "Wrong Pod assignment"
                pure xs
            )
            bindings
      case ticket.volumes of
        Nothing -> pure xs
        Just volumes -> do
          bound <-
            readIORef resolved >>= \case
              Just (t, claims) | t == ticket -> pure claims
              _ -> do
                claims <- concat <$> mapM claimOf (NE.toList volumes)
                atomicWriteIORef resolved (Just (ticket, claims))
                pure claims
          let chosen = [p | p <- xs, any (`elem` bound) (claimsOf p)]
              -- A guest moves with its launcher and the Pods that attach its
              -- hotplugged volumes.
              podOwners p = [txt o ["uid"] | Array os <- [at p ["metadata", "ownerReferences"]], o <- foldr (:) [] os, txt o ["kind"] == "Pod"]
              guests = [meta p "uid" | p <- chosen, VM.launcher p] ++ concatMap podOwners chosen
          pure [p | p <- xs, any (`elem` bound) (claimsOf p) || meta p "uid" `elem` guests || any (`elem` guests) (podOwners p)]
    -- The claim that a PersistentVolume is bound to.
    claimOf name = do
      (code, pv) <- api cfg "GET" ("/api/v1/persistentvolumes/" <> name) Null
      let ref = at pv ["spec", "claimRef"]
          ns = txt ref ["namespace"]
          claim = txt ref ["name"]
      if code == 404 && txt pv ["details", "name"] == name
        then pure []
        else do
          check (code == 200 && meta pv "name" == name) ("Cannot read PersistentVolume " ++ T.unpack name ++ ": HTTP " ++ show code)
          if not (validName ns && validName claim)
            then pure []
            else do
              (found, pvc) <- api cfg "GET" ("/api/v1/namespaces/" <> ns <> "/persistentvolumeclaims/" <> claim) Null
              check (found `elem` [200, 404]) ("Cannot read PersistentVolumeClaim " ++ T.unpack (ns <> "/" <> claim) ++ ": HTTP " ++ show found)
              pure [(ns, claim) | found == 200, meta pvc "uid" == txt ref ["uid"], txt pvc ["spec", "volumeName"] == name]
    -- Generic ephemeral volumes count too. Their Pods refuse the turn.
    claimsOf p = case at p ["spec", "volumes"] of
      Array vs ->
        [ (meta p "namespace", c)
        | v <- foldr (:) [] vs,
          c <- [txt v ["persistentVolumeClaim", "claimName"] | field v "persistentVolumeClaim" /= Null] ++ [meta p "name" <> "-" <> txt v ["name"] | field v "ephemeral" /= Null]
        ]
      _ -> []
    confirms destinations evidence rs p = do
      guest <- if VM.launcher p then VM.restarted cfg p else pure True
      case evidence of
        _ | not guest -> pure False
        Nothing -> pure True
        Just proof -> Volumes.replacement cfg.ephemeralDrivers (get cfg) proof p destinations rs
    -- Once isolation is enforced, the Pods of a worker that does not
    -- support it cannot return there. They need room elsewhere first.
    sheltered isolation group xs = case isolation of
      Just p | p.phase == Isolation.Enforced -> do
        let bound = [x | x <- xs, not (exempt p x), n <- group, meta n "name" == scheduled x, at n ["metadata", "labels", eligibleLabel] /= String "v1"]
        if null bound
          then pure (Right ())
          else (`accommodate` map (successorOf isolation) bound) <$> observe cfg (map (flip meta "name") group)
      _ -> pure (Right ())
    eligibleLabel = Key.fromText (capabilityLabel userNamespaces)
    -- Verdicts hold for the same workers, node services and isolation
    -- policy.
    judged isolation handover =
      judgePods verdicts . T.unwords $
        [b.nodeName <> "=" <> b.nodeUID | b <- bindings] ++ [T.pack (show handover)] ++ concat [[p.revision, T.pack (show p.phase)] | Just p <- [isolation]]
    -- The claims of a confined guest stay with it on its worker.
    volumeProofs isolation surroundings xs confined =
      case [p | p <- xs, usesClaim p, meta p "uid" `notElem` confined] of
        [] -> pure Map.empty
        users -> do
          world <- surroundings
          -- A single pass can reuse the attachment inventory, driver limits
          -- and volume identities. Recheck them in the next eviction step.
          seen <- newIORef Map.empty
          let readOnce path = do
                cache <- readIORef seen
                case Map.lookup path cache of
                  Just value -> pure value
                  Nothing -> do
                    value <- get cfg path
                    atomicWriteIORef seen (Map.insert path value cache)
                    pure value
              place _ _ proofs [] = pure proofs
              place here slots proofs (p : ps) = do
                let uid = meta p "uid"
                    successor = successorOf isolation p
                    remaining = [successorOf isolation v | multi, v <- xs, meta v "uid" /= uid, Map.notMember (meta v "uid") proofs]
                targets <- either (\why -> fail (T.unpack (meta p "namespace" <> "/" <> meta p "name" <> ": " <> why))) pure (feasible here uid successor)
                let viable = Map.fromList [(meta n "name", n) | n <- targets, isRight (sequential (relocated here successor n) remaining)]
                    handover = Volumes.Handover cfg.storageClasses cfg.ephemeralDrivers (injected isolation p Null) False
                Just (proof, chosen, occupied) <- Volumes.reserve readOnce handover p (Map.map (flip meta "uid") viable) slots
                target <- maybe (fail "Volume placement lost its destination") pure (Map.lookup chosen viable)
                -- Each replacement has to be Ready before the next eviction.
                -- Account for it on the same host that met its CSI constraints.
                let next = if multi then relocated here successor target else here
                place next (if multi then occupied else slots) (Map.insert uid proof proofs) ps
          place world Map.empty Map.empty users
    usesClaim p = case at p ["spec", "volumes"] of
      Array vs -> any ((/= Null) . flip field "persistentVolumeClaim") vs
      _ -> False
    -- The launchers of guests that no other worker can host now, as with a
    -- device that only their worker has. KubeVirt starts such a guest again
    -- once its worker reopens, so nothing waits for it elsewhere.
    confinedGuests isolation surroundings xs
      | multi || not (any VM.launcher xs) = pure []
      | otherwise = do
          world <- surroundings
          pure [meta p "uid" | p <- xs, VM.launcher p, unplaceable world (meta p "uid") (successorOf isolation p)]
    -- Open workers without taints outside the turn, on other machines in a
    -- shared turn.
    elsewhere group
      | multi = outside cfg group
      | otherwise = openWhere cfg (\n -> untainted n && meta n "name" `notElem` map (.nodeName) bindings)
    candidatesFor group = (\world -> (world.nodes, world.pods)) <$> elsewhere group
    replacements group = do
      -- The running replacement already consumes its request on this Node.
      (external, allPods) <- candidatesFor group
      let destinations = Map.fromList [(meta n "name", meta n "uid") | n <- external]
      pure (destinations, [p | p <- allPods, alive p, condition p, txt p ["status", "phase"] == "Running", Map.member (scheduled p) destinations])
    update l phase = do
      Just (Turn t ds moves _) <- holder l
      check (t == ticket) "Foreign maintenance owner"
      commit l (Just (Turn ticket ds moves phase)) >>= maybe (fail "Drain operation changed concurrently") pure
    change :: Int -> Bool -> Binding -> IO ()
    change remaining close b = do
      n <- liveNode b
      check (if close then not (cordoned n) && marker n == Null else owns n) "Cordon ownership changed"
      Just (Turn t _ _ phase) <- get cfg lockPath >>= holder
      check (t == ticket && case phase of Cordoning -> close; Releasing {} -> not close; _ -> False) "Turn changed"
      ts <- taints n
      check (not (any reserved ts)) "Unexpected maintenance taint"
      let value = if close then String ticket.operation else Null
      labels <- if close then pure [] else fst <$> certified n b
      (code, new) <- patch cfg (nodePath b) n (("annotations" .= object ["idr.io/draining" .= value]) : ["labels" .= object labels | not (null labels)]) ["spec" .= object ["unschedulable" .= close]]
      if code == 409 && remaining > 0
        then change (remaining - 1) close b
        else check (code == 200 && meta new "uid" == b.nodeUID && marker new == value && cordoned new == close) "Failed to update Node cordon"
    restored devices group ds previous = do
      current <- pods
      let incapable = [meta n "name" | n <- group, at n ["metadata", "labels", eligibleLabel] == Null]
      -- A worker can return to a generation without the capability. Nothing
      -- that needs it can arrive there, so its absence must not hold the turn.
      excluded <- if null incapable then pure [] else filter (awaitsLabel incapable) <$> (get cfg "/api/v1/pods" >>= items "PodList")
      let onWorker node uid = any (\p -> daemonOwner p == uid && scheduled p == node) current
          absent (Daemon node uid _ provider) = provider == Nothing && node `elem` incapable && any (\p -> daemonOwner p == uid && awaitsLabel [node] p) excluded && not (onWorker node uid)
      -- A returning Pod may not have appeared yet. Check its owner by
      -- UID, including DaemonSets that needed no explicit declaration.
      managed <- once $ do
        sets <- get cfg "/apis/apps/v1/daemonsets" >>= items "DaemonSetList"
        check (all (\s -> all (not . T.null . meta s) ["uid", "resourceVersion"]) sets) "Incomplete DaemonSet identities"
        pure (Set.fromList [meta s "uid" | s <- sets, alive s])
      let departed (Daemon node uid _ _)
            | onWorker node uid = pure False
            | otherwise = Set.notMember uid <$> managed
      flagged <- forM (filter (not . absent) ds) $ \d -> (,) d <$> departed d
      let (left, returning) = partition snd flagged
          -- A cancelled drain returns the worker's Pods of a node service as
          -- Begin accepts them. Its current template can wait for the switch.
          readyDaemon (Daemon node uid _ Nothing) | null previous = do
            let own = [p | p <- current, daemonOwner p == uid, scheduled p == node, alive p, not (finished p)]
            check (not (null own)) "Waiting for the DaemonSet's Pod"
            verifyPods (verifyPod cfg Nothing False False (Just current)) own
            pure []
          readyDaemon (Daemon node uid original provider) = do
            let matches p = case daemon cfg p of
                  Just (Daemon worker controller podUID policy) -> worker == node && controller == uid && provider == policy && (null previous || podUID /= original)
                  _ -> False
            p <- case filter matches current of
              [p] | condition p && alive p -> pure p
              _ -> fail "Waiting for Ready daemon"
            _ <- verifyPod cfg Nothing False False Nothing p
            Just n <- pure (find ((== node) . flip meta "name") group)
            let old = [beat | (i, _, _, Just beat) <- previous, i == meta n "uid"]
            case provider of
              Nothing -> pure []
              Just profile -> do
                when (profile.kind == "virt-handler" && not (null previous)) $ check (not (null old)) "Missing old handler heartbeat"
                proof <- Providers.proof cfg devices profile n p (case old of [v] -> Just v; _ -> Nothing)
                pure [proof]
      proofs <- concat <$> mapM (readyDaemon . fst) returning
      forM_ left $ \(Daemon node uid _ _, _) ->
        logLine ("No managed DaemonSet has UID " ++ T.unpack uid ++ " any more, so worker " ++ T.unpack node ++ " returns without its Pod")
      pure proofs
    restore devices l group ds previous
      | null ds = pure Done
      | otherwise = do
          restoring <- update l (Restoring previous [])
          -- Its DaemonSets can only return to a worker that has proven its
          -- capabilities. The cordon still keeps applications away.
          settled <- forM (zip bindings group) $ \(b, n) -> do
            ts <- taints n
            (labels, decided) <- certified n b
            let matches = filter reserved ts
                changed = any (\(k, v) -> at n ["metadata", "labels", k] /= v) labels
            when (decided && (not (null matches) || changed)) $ do
              check (matches `elem` [[], [taint]]) "Foreign maintenance taint"
              amend n "Failed to restore daemon admission" owns $ \current -> do
                check (owns current && filter reserved (taintsOf current) `elem` [[], [taint]]) "Foreign maintenance taint"
                pure (["labels" .= object labels | not (null labels)], ["spec" .= object ["taints" .= filter (not . reserved) (taintsOf current)]])
            pure decided
          evidence <- if and settled then try @IOException (restored devices group ds previous) else pure (Left (userError "Waiting for the worker to prove its capabilities"))
          case evidence of
            Left e -> pure (Waiting (displayException e))
            Right [] -> pure Done
            Right providers -> do
              _ <- update restoring (Restoring previous providers)
              pure (CheckProviders providers)
    rollbackDaemons devices l group ds = do
      result <- restore devices l group ds []
      case result of
        Done -> do
          refreshed <- get cfg lockPath
          Just (Turn owner _ _ (Restoring [] _)) <- holder refreshed
          check (owner == ticket) "Unexpected restoration"
          nodes <- mapM liveNode bindings
          release refreshed nodes []
        other -> pure other
    release l group previous = do
      result <- try (ready group previous)
      case result of
        Left e -> pure (Waiting (displayException @IOException e))
        Right () -> do
          Just (Turn _ _ _ phase) <- holder l
          let unsettled = case phase of
                Available -> False
                Sealed _ -> False
                Restoring _ _ -> False
                _ -> True
          check (Policy.release (map (flip meta "uid") group == map (.nodeUID) bindings) (all condition group) (all owns group) unsettled) "Unsafe release"
          let verified = case phase of Restoring _ ps -> ps; _ -> []
          locked <- update l (Releasing previous verified)
          completeRelease locked
    completeRelease locked = do
      Just (Turn _ (_, _, guests, _) _ (Releasing previous _)) <- holder locked
      forM_ guests $ \g -> when (g.progress /= VM.Planned) (VM.unlock cfg g)
      forM_ bindings $ \b -> do
        n <- liveNode b
        if owns n
          then change 3 False b
          else check (not (cordoned n) && marker n == Null) "Foreign cordon during release"
      _ <- commit locked Nothing >>= maybe (fail "Cannot release drain turn") pure
      -- Only a turn that stopped its workers has their samples. A cancel can
      -- end with Finish, after the worker checked its providers, but never
      -- one of a turn to stage volumes again, which has no providers.
      let result
            | not (null previous) = "completed"
            | isJust ticket.volumes && req.action == Finish = "restaged"
            | otherwise = "cancelled"
      count "idr_kubernetes_drain_turns_total" [("result", result)] 1
      pure Done
    detachedFrom group ds = Providers.detached cfg group [provider | Daemon _ _ _ (Just provider) <- ds]
    step isolation l group (ds, proofs, _, _) allowed = do
      -- A rollback also leaves a generation on which the worker or its node
      -- services are not Ready. In a drain, a Withdraw follows a Step.
      let proceeding = req.action == Step
      when proceeding (passing (ready group []))
      (xs, history) <- residentPods
      let collect reply = pure (if null history then reply else Collect history reply)
      open <-
        filterM
          ( \n -> do
              ts <- taints n
              check (filter reserved ts `elem` [[], [taint]]) "Unknown daemon exclusion"
              pure (not (null ds) && not (any reserved ts))
          )
          group
      let excluded = length open /= length group
      judged isolation (not (null ds)) (verifyPod cfg isolation multi (not (null ds)) (if proceeding && not excluded then Just xs else Nothing)) xs
      let (done, running) = partition finished xs
          (agents, apps) = partition ((/= Nothing) . daemon cfg) running
          present = mapMaybe (daemon cfg) agents
      -- Until their exclusion, a rollout can replace the workers' Pods of a
      -- planned DaemonSet.
      when (not excluded && any (`notElem` ds) present && all (\d -> any (sameSet d) ds) present) $ do
        Just (Turn _ (_, ps, gs, is) moves phase) <- holder l
        _ <- commit l (Just (Turn ticket (replan present ds, ps, gs, is) moves phase)) >>= maybe (fail "Drain operation changed concurrently") pure
        transient "A rollout replaced DaemonSet Pods, checking again"
      check (all (`elem` ds) present) "Unplanned DaemonSet replacement"
      surroundings <- once (elsewhere group)
      confinedNow <- confinedGuests isolation surroundings apps
      -- A guest that no other worker could host when the turn began has no
      -- proof for its claims, and stays too.
      let confined = confinedNow ++ [meta p "uid" | p <- apps, VM.launcher p, usesClaim p, Map.notMember (meta p "uid") proofs]
      currentProofs <- volumeProofs isolation surroundings apps confined
      check (Map.isSubmapOf currentProofs proofs) "PVC authorization changed before eviction"
      case (done, apps, agents) of
        (p : _, _, _) -> post l p Nothing False
        (_, [], _) -> do
          -- Other Pods keep their volumes in a turn to stage some again. The
          -- worker waits for the kubelet to unstage those itself.
          safe <- if isJust ticket.volumes then pure True else detachedFrom group ds
          if not safe
            then pure (Waiting "Waiting for CSI volume detachment")
            else
              if null agents && null open
                then collect Empty
                else
                  if not allowed
                    then collect (CheckDaemons (map (flip meta "uid") agents))
                    else do
                      -- A surging DaemonSet can lose its old Pod on a tainted node.
                      -- Delay exclusion until the worker has verified local teardown.
                      forM_ open $ \n ->
                        amend n "Failed to close daemon admission" owns $ \current -> do
                          check (owns current && not (any reserved (taintsOf current))) "Node changed before daemon withdrawal"
                          pure ([], ["spec" .= object ["taints" .= (taint : taintsOf current)]])
                      case agents of
                        [] -> pure Held
                        p : _ -> post l p Nothing False
        (_, p : _, _) -> do
          -- Its recorded verdict can predate a change of its controller.
          parent <- verifyPod cfg isolation multi (not (null ds)) Nothing p
          sheltered isolation group [p] >>= \case
            Left why -> pure (Waiting (T.unpack why))
            Right () -> do
              check (not allowed) "Application arrived during DaemonSet withdrawal"
              statuses <- concat <$> mapM (\k -> Providers.optional (at p ["status", k])) ["initContainerStatuses", "containerStatuses"]
              let evidence = Map.lookup (meta p "uid") currentProofs
                  controller = maybe (lineage p) id parent
                  staying = meta p "uid" `elem` confined
                  -- Its successor can wait for the same image, which only the
                  -- deployment of another worker brings.
                  lacksImage = isNothing (standaloneOf controller) && any (\c -> txt c ["state", "waiting", "reason"] == "ErrImageNeverPull") statuses
                  ordinary = not multi && null ds && isNothing evidence && isNothing (standaloneOf controller)
              replacement <-
                if Policy.skipWait (VM.launcher p) multi staying lacksImage ordinary
                  then pure Nothing
                  else do
                    snapshot <- if multi then capacity isolation surroundings apps else get cfg "/api/v1/pods" >>= items "PodList"
                    check (controller /= "") "Unverifiable replacement"
                    pure (Just (controller, [meta v "uid" | v <- snapshot, inScope controller v], evidence))
              forM_ (standaloneOf controller) $ \_ -> requestSuccessor p
              post l p replacement staying
    -- Asks the publisher of a standalone Pod to create it again once it is
    -- gone, which the drain then waits for.
    requestSuccessor p = do
      let path = successorPath p
      (found, existing) <- api cfg "GET" path Null
      check (found `elem` [200, 404]) ("Cannot read the request for a successor: HTTP " ++ show found)
      request <-
        if found == 200
          then pure existing
          else do
            (code, created) <- api cfg "POST" (replacementsPath (meta p "namespace")) (successorRequest p)
            check (code == 201) ("Cannot ask the publisher for a successor: HTTP " ++ show code)
            pure created
      check (ownRequest p request) "Foreign request for a successor"
      unless (txt request ["status", "phase"] == "Replacing") $ do
        let status = object ["phase" .= String "Replacing", "reason" .= String "", "message" .= String "A worker drain moves the Pod", "replacementUID" .= String ""]
        (patched, _) <- api cfg "PATCH" (path <> "/status") (object ["metadata" .= object ["uid" .= meta request "uid"], "status" .= status])
        check (patched == 200) ("Cannot ask the publisher for a successor: HTTP " ++ show patched)
    post l p replacement staying = do
      let uid = meta p "uid"
      now <- getCurrentTime
      posting <- update l (Posting now uid replacement)
      (code, result) <- evict cfg p ""
      if
        | code == 429 -> update posting Available >> pure (Waiting ("Eviction refused, check disruption budget for " ++ T.unpack (meta p "name")))
        | code `elem` [404, 409] -> update posting Available >> pure (Waiting "Pod changed, checking again")
        | code `elem` [403, 422] -> update posting Available >> fail ("The API server refuses to evict " ++ T.unpack (meta p "namespace" <> "/" <> meta p "name" <> ": " <> txt result ["message"]))
        | code `elem` [200, 201] && txt result ["status"] == "Success" -> do
            when (VM.launcher p) $ count "idr_kubernetes_drain_guest_restarts_total" [("namespace", meta p "namespace"), ("placement", if staying then "same-worker" else "other-worker")] 1
            when staying $ logLine ("Shut down the guest of " ++ T.unpack (meta p "namespace" <> "/" <> meta p "name") ++ " until its worker reopens: no other worker can host it")
            update posting (Pending uid replacement) >> pure Held
        | otherwise -> fail ("Unconfirmed eviction, HTTP " ++ show code)
