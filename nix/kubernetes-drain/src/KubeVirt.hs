{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

module KubeVirt where

import API
import Control.Exception (IOException, displayException, try)
import Control.Monad (filterM, forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.List (find, nub, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import GHC.Generics (Generic)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Placement (World, feasible, relocated, unplaceable)
import Placement qualified
import Protocol
import Providers (available, optional)

data Progress = Planned | Pinning | Submitting UTCTime | Denied Int | InFlight Text | Arrived Text Text [Text] | Abandoned
  deriving (Eq, Generic, FromJSON, ToJSON)

data Guest = Guest
  { namespace, name, vmUID, vmiUID, source, sourceUID, launcher, launcherUID, strategy, job :: Text,
    attachments :: [Text],
    target, targetUID :: Text,
    progress :: Progress
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

lockKey :: Key
lockKey = "idr.io/migration-lock"

base :: Text -> Text
base ns = "/apis/kubevirt.io/v1/namespaces/" <> ns <> "/"

vmPath, vmiPath, jobs :: Guest -> Text
vmPath g = base g.namespace <> "virtualmachines/" <> g.name
vmiPath g = base g.namespace <> "virtualmachineinstances/" <> g.name
jobs g = base g.namespace <> "virtualmachineinstancemigrations"

owner :: Text -> Text -> Value -> IO Value
owner version kind v = do
  refs <- list (at v ["metadata", "ownerReferences"])
  case refs of
    [r]
      | field r "controller" == Bool True
          && txt r ["apiVersion"] == version
          && txt r ["kind"] == kind
          && validName (txt r ["name"])
          && txt r ["uid"] /= "" ->
          pure r
    _ -> fail ("Missing unique " ++ T.unpack kind ++ " controller")

label :: Value -> Key -> Text
label x k = txt x ["metadata", "labels", k]

annotation :: Value -> Key -> Text
annotation x k = txt x ["metadata", "annotations", k]

active :: Value -> Bool
active v = alive v && condition v && txt v ["status", "phase"] == "Running"

launcher :: Value -> Bool
launcher p = label p "kubevirt.io" == "virt-launcher"

-- A migration is not a Pod eviction. Do not start one under a blocking
-- budget. Unsupported selectors cannot prove that a budget is unrelated.
budgets :: Server -> Value -> IO ()
budgets cfg p = do
  let path = "/apis/policy/v1/namespaces/" <> meta p "namespace" <> "/poddisruptionbudgets"
  ps <- get cfg path >>= items "PodDisruptionBudgetList"
  forM_ ps $ \budget -> do
    let selector = at budget ["spec", "selector"]
    matches <- case field selector "matchLabels" of
      Null -> pure True
      Object m -> pure (all (\(k, v) -> at p ["metadata", "labels", k] == v) (K.toList m))
      _ -> fail "Malformed disruption budget"
    when (selector /= Null && matches) $
      check
        ( alive budget
            && field selector "matchExpressions" == Null
            && at budget ["status", "observedGeneration"] == at budget ["metadata", "generation"]
            && case at budget ["status", "disruptionsAllowed"] of Number n -> n > 0; _ -> False
        )
        "Disruption budget prevents verified live migration"

-- How a guest leaves a worker, as its VirtualMachine's evictionStrategy
-- has KubeVirt treat an eviction of its launcher: the drain migrates the
-- guest, or evicts the launcher, which shuts the guest down.
data Leave = Migrate | Restart deriving (Eq)

-- This may not be inferred from the VMI alone: KubeVirt fills in a
-- cluster default when constructing instances.
leave :: Value -> Value -> IO Leave
leave vm vmi = do
  live <- migratable vmi
  let strategy = txt vmi ["spec", "evictionStrategy"]
  check (strategy /= "" && txt vm ["spec", "template", "spec", "evictionStrategy"] == strategy) "Missing VM eviction intent: set evictionStrategy in the template of the VirtualMachine"
  case strategy of
    "LiveMigrate" -> pure Migrate
    "LiveMigrateIfPossible" -> pure (if live then Migrate else Restart)
    "None" -> pure Restart
    _ -> fail ("Move or stop the VM through KubeVirt: evictionStrategy " ++ T.unpack strategy)

intent :: Guest -> Value -> Value -> IO ()
intent g vm vmi = do
  r <- owner "kubevirt.io/v1" "VirtualMachine" vmi
  check
    ( txt r ["uid"] == g.vmUID
        && txt r ["name"] == g.name
        && alive vm
        && alive vmi
        && meta vm "uid" == g.vmUID
        && meta vmi "uid" == g.vmiUID
        && g.strategy `elem` ["LiveMigrate", "LiveMigrateIfPossible"]
        && txt vm ["spec", "template", "spec", "evictionStrategy"] == g.strategy
        && txt vmi ["spec", "evictionStrategy"] == g.strategy
    )
    "Missing VM live migration intent or changed identity"

readPair :: Server -> Guest -> IO (Value, Value)
readPair cfg g = do
  check (g.namespace `elem` cfg.kubevirtNamespaces) "Migration authority withdrawn"
  vm <- get cfg (vmPath g)
  vmi <- get cfg (vmiPath g)
  intent g vm vmi
  pure (vm, vmi)

migratable :: Value -> IO Bool
migratable vmi = do
  conditions <- list (at vmi ["status", "conditions"])
  pure ([txt c ["status"] | c <- conditions, txt c ["type"] == "LiveMigratable"] == ["True"])

-- KubeVirt retains recent completed launchers, including their activePods
-- entries. Only a completed migration naming this exact source can account
-- for one. A retained Pod is never submitted for eviction. One that is being
-- deleted is a resident until it is gone, as the launcher of a guest that the
-- drain shut down.
retained :: Server -> Value -> IO Bool
retained cfg p
  | not (launcher p && txt p ["status", "phase"] == "Succeeded" && ns `elem` cfg.kubevirtNamespaces) = pure False
  | at p ["metadata", "deletionTimestamp"] /= Null = pure False
  | otherwise = about ("Completed launcher " <> ns <> "/" <> meta p "name") $ do
      ref <- owner "kubevirt.io/v1" "VirtualMachineInstance" p
      let name = txt ref ["name"]
          uid = txt ref ["uid"]
          node = scheduled p
      vmi <- get cfg (base ns <> "virtualmachineinstances/" <> name)
      check
        ( alive p
            && alive vmi
            && meta vmi "uid" == uid
            && label p "kubevirt.io/created-by" == uid
            && annotation p "kubevirt.io/domain" == name
            && txt p ["spec", "restartPolicy"] == "Never"
            && not (condition p)
            && at vmi ["status", "activePods", Key.fromText (meta p "uid")] == String node
        )
        "Unverified retired launcher"
      cs <- list (at p ["status", "containerStatuses"])
      spec <- list (at p ["spec", "containers"])
      check
        ( not (null spec)
            && sort (map (flip txt ["name"]) spec) == sort (map (flip txt ["name"]) cs)
            && all (\c -> at c ["state", "terminated", "exitCode"] == Number 0) cs
        )
        "Source containers have not exited"
      ms <- get cfg (base ns <> "virtualmachineinstancemigrations") >>= items "VirtualMachineInstanceMigrationList"
      let matches job =
            let m = at job ["status", "migrationState"]
             in alive job
                  && txt job ["spec", "vmiName"] == name
                  && txt job ["status", "phase"] == "Succeeded"
                  && txt m ["migrationUid"] == meta job "uid"
                  && field m "completed" == Bool True
                  && field m "failed" /= Bool True
                  && txt m ["sourceNode"] == node
                  && txt m ["sourcePod"] == meta p "name"
                  && txt m ["targetNode"] `notElem` ["", node]
      check (length (filter matches ms) == 1) "No successful migration accounts for it. If its guest has stopped, start the guest again or delete its VirtualMachineInstance. Otherwise delete the Pod"
      pure True
  where
    ns = meta p "namespace"

-- The guest by namespace, name and instance UID.
type Instance = (Text, Text, Text)

instanceOf :: Guest -> Instance
instanceOf g = (g.namespace, g.name, g.vmiUID)

checkLauncher :: Server -> Instance -> Value -> Value -> Text -> Value -> [Value] -> IO [Text]
checkLauncher cfg (ns, name, vmiUID) vm vmi node p pods = do
  ref <- owner "kubevirt.io/v1" "VirtualMachineInstance" p
  let uid = meta p "uid"
      entries = at vmi ["status", "activePods"]
  unless (entries == object [Key.fromText uid .= node]) $ do
    allPods <- get cfg "/api/v1/pods" >>= items "PodList"
    let other a = launcher a && meta a "namespace" == ns && label a "kubevirt.io/created-by" == vmiUID && meta a "uid" /= uid
        others = filter other allPods
    old <- filterM (retained cfg) others
    check (old == others && entries == object [Key.fromText (meta a "uid") .= scheduled a | a <- p : old]) "Unverified active launchers"
  check
    ( active p
        && launcher p
        && meta p "namespace" == ns
        && scheduled p == node
        && txt ref ["name"] == name
        && txt ref ["uid"] == vmiUID
        && label p "kubevirt.io/created-by" == vmiUID
        && annotation p "kubevirt.io/domain" == name
    )
    "Unverified active launcher"
  volumes <- optional (at p ["spec", "volumes"])
  when (any ((/= Null) . flip field "emptyDir") volumes) $
    check (all (\v -> annotation v "idr.io/disposable-empty-dir" == "true") [p, vmi, at vm ["spec", "template"]]) "VM scratch needs explicit emptyDir opt-in"
  states <- optional (at vmi ["status", "volumeStatus"])
  let hot = [s | s <- states, field s "hotplugVolume" /= Null]
      ids = nub [txt s ["hotplugVolume", "attachPodUID"] | s <- hot]
  check (all (\s -> field s "phase" == String "Ready") hot) "Hotplug operation in progress"
  forM_ ids $ \i -> do
    Just a <- pure (find ((== i) . flip meta "uid") pods)
    r <- owner "v1" "Pod" a
    check
      ( active a
          && label a "kubevirt.io" == "hotplug-disk"
          && scheduled a == node
          && txt r ["uid"] == uid
          && txt r ["name"] == meta p "name"
          && meta a "namespace" == ns
      )
      "Unverified hotplug owner"
    av <- optional (at a ["spec", "volumes"])
    check (all ((== Null) . flip field "emptyDir") av) "Unverified hotplug scratch"
  pure (sort ids)

verifySource :: Server -> Guest -> [Value] -> Bool -> IO ()
verifySource cfg g pods pinned = do
  (vm, vmi) <- readPair cfg g
  live <- migratable vmi
  let status = field vmi "status"
      previous = field status "migrationState"
      locked = all (\v -> annotation v lockKey == g.job) [vm, vmi]
  check
    ( active vmi
        && txt status ["nodeName"] == g.source
        && field status "evacuationNodeName" == Null
        && (previous == Null || field previous "completed" == Bool True)
        && at vmi ["spec", "nodeSelector", "kubernetes.io/hostname"] == Null
        && live
        && (if pinned then Policy.migrate (g.strategy /= "") live locked else all (\v -> annotation v lockKey == "") [vm, vmi])
    )
    "KubeVirt did not confirm a stable migratable source"
  Just p <- pure (find ((== g.launcherUID) . flip meta "uid") pods)
  ids <- checkLauncher cfg (instanceOf g) vm vmi g.source p pods
  check (ids == g.attachments) "Changed source attachments"
  budgets cfg p
  ms <- get cfg (jobs g) >>= items "VirtualMachineInstanceMigrationList"
  check
    ( all
        ( \m ->
            meta m "name" /= g.job
              && ( txt m ["spec", "vmiName"] /= g.name
                     || txt m ["status", "phase"] `elem` ["Failed", "Succeeded"]
                 )
        )
        ms
    )
    "Conflicting migration"

-- Recheck the VAP on the serving API before writing either ticket.
probe :: Server -> Text -> Value -> IO ()
probe cfg path v = do
  (code, result) <- patch cfg (path <> "?dryRun=All") v ["annotations" .= object [lockKey .= String "probe"]] []
  check (code `elem` [403, 422] && cfg.probe `T.isInfixOf` txt result ["message"]) "Missing migration admission fence"

-- Only a named 404 proves that the object is gone. A missing API route
-- during an upgrade says nothing about a lock we still have to remove.
readLock :: Server -> Guest -> Text -> IO Value
readLock cfg g path = do
  (code, v) <- api cfg "GET" path Null
  if code == 404 && txt v ["details", "name"] == g.name
    then pure Null
    else do
      check (code == 200 && meta v "name" == g.name && meta v "uid" /= "") ("Cannot read " ++ T.unpack path ++ ": HTTP " ++ show code)
      pure v

-- Lock both objects. A cancel skips one that is gone or was replaced, which no
-- late conditional patch can match.
reserve :: Server -> Guest -> Bool -> IO () -> IO ()
reserve cfg g cancelling fence =
  forM_ [(vmPath g, g.vmUID), (vmiPath g, g.vmiUID)] $ \(path, uid) -> do
    v <- readLock cfg g path
    let present = alive v && meta v "uid" == uid
        held = annotation v lockKey
    check (present || cancelling) "VM or VMI was replaced"
    when present $ do
      check (held == "" || held == g.job) "Foreign migration lock"
      unless (held == g.job) $ do
        probe cfg path v
        fence
        (status, new) <- patch cfg path v ["annotations" .= object [lockKey .= g.job]] []
        check (status == 200 && meta new "uid" == uid && annotation new lockKey == g.job) "Failed to set migration lock"

-- Remove the guest's lock from those of its objects that still exist.
unlock :: Server -> Guest -> IO ()
unlock cfg g = forM_ [(vmiPath g, g.vmiUID), (vmPath g, g.vmUID)] $ \(path, uid) -> do
  v <- readLock cfg g path
  when (alive v && meta v "uid" == uid && annotation v lockKey == g.job) $ do
    probe cfg path v
    (status, new) <- patch cfg path v ["annotations" .= object [lockKey .= Null]] []
    check (status == 200 && annotation new lockKey == "") "Failed to remove migration lock"

-- The guests that migrate. The launchers of the others leave like other
-- Pods, which the caller judges with restartable. The caller also waits for
-- those that are being deleted, whose instance may be gone.
preflight :: Server -> Text -> [Value] -> IO World -> (Value -> Value) -> [Value] -> IO ([Guest], IO World)
preflight cfg token nodes surroundings successor pods
  | null launchers = pure ([], surroundings)
  | otherwise = surroundings >>= planned launchers
  where
    launchers = [p | p <- pods, launcher p, alive p]
    -- Each guest needs room next to the ones planned before it.
    planned [] world = pure ([], pure world)
    planned (p : rest) world =
      plan world p >>= \case
        Nothing -> planned rest world
        Just (g, target) -> do
          (guests, after) <- planned rest (relocated world (arriving p) target)
          pure (g : guests, after)
    plan world p = do
      let ns = meta p "namespace"
      enabled cfg ns
      r <- owner "kubevirt.io/v1" "VirtualMachineInstance" p
      let name = txt r ["name"]
          source = scheduled p
          job = "idr-drain-" <> T.take 48 (T.pack (show (hash (bytes (token, ns, txt r ["uid"])) :: Digest SHA256)))
      src <- maybe (fail "Missing VM source node") pure (find ((== source) . flip meta "name") nodes)
      vmi <- passing (get cfg (base ns <> "virtualmachineinstances/" <> name))
      vmRef <- owner "kubevirt.io/v1" "VirtualMachine" vmi
      vm <- get cfg (base ns <> "virtualmachines/" <> name)
      how <- leave vm vmi
      if how == Restart
        then pure Nothing
        else do
          check (at vmi ["spec", "nodeSelector", "kubernetes.io/hostname"] == Null) "A kubernetes.io/hostname node selector pins the guest to its worker: give it evictionStrategy None"
          target <- destination world p
          let partial =
                Guest
                  ns
                  name
                  (txt vmRef ["uid"])
                  (txt r ["uid"])
                  source
                  (meta src "uid")
                  (meta p "name")
                  (meta p "uid")
                  (txt vmi ["spec", "evictionStrategy"])
                  job
                  []
                  (meta target "name")
                  (meta target "uid")
                  Planned
          attachments <- checkLauncher cfg (instanceOf partial) vm vmi source p pods
          let g = partial {attachments = attachments}
          verifySource cfg g pods False
          -- Bootstrap can still be applying the policy and the grants of the
          -- same deployment.
          passing (probe cfg (vmPath g) vm >> probe cfg (vmiPath g) vmi)
          pure (Just (g, target))
    destination world p = do
      ready <- filterM available world.nodes
      let hosts = [n | n <- ready, label n "kubernetes.io/hostname" == meta n "name"]
          uid = meta p "uid"
          roomy = case feasible world uid (arriving p) of
            Right fits -> [n | n <- hosts, meta n "uid" `elem` map (`meta` "uid") fits]
            -- Where the model cannot judge, KubeVirt finds out.
            Left _ -> if length nodes > 1 || unplaceable world uid (arriving p) then [] else hosts
      case roomy of
        [] -> fail ("No eligible KubeVirt destination has room for " ++ T.unpack (meta p "namespace" <> "/" <> meta p "name"))
        n : _ -> pure n
    -- The launcher of the migrated guest. The present one can still name the
    -- worker that an earlier migration asked for.
    arriving p = case successor p of
      Object o
        | Object spec <- field (Object o) "spec",
          Object labels <- field (Object spec) "nodeSelector" ->
            Object (K.insert "spec" (Object (K.insert "nodeSelector" (Object (K.delete "kubernetes.io/hostname" labels)) spec)) o)
      v -> v

enabled :: Server -> Text -> IO ()
enabled cfg ns = check (ns `elem` cfg.kubevirtNamespaces && validName ns) "KubeVirt guests are not enabled in this namespace"

-- KubeVirt lets the eviction shut the guest down, and the VirtualMachine
-- starts the guest again wherever it fits, on its own worker once that
-- reopens. With runStrategy RerunOnFailure, the guest would stay off, since
-- its shutdown succeeds. Hotplugged volumes attach through Pods of the
-- launcher, which a drain cannot move. Returns the VirtualMachine and its
-- instance.
restartable :: Server -> Value -> IO (Value, Value)
restartable cfg p = do
  let ns = meta p "namespace"
      node = scheduled p
  enabled cfg ns
  r <- owner "kubevirt.io/v1" "VirtualMachineInstance" p
  let name = txt r ["name"]
  vmi <- get cfg (base ns <> "virtualmachineinstances/" <> name)
  vmRef <- owner "kubevirt.io/v1" "VirtualMachine" vmi
  vm <- get cfg (base ns <> "virtualmachines/" <> name)
  how <- leave vm vmi
  check (Policy.restartGuest (how == Restart) (txt vm ["spec", "runStrategy"] == "Always")) $
    if how == Restart
      then "Set runStrategy Always to start the VM again after the drain, or move it through KubeVirt"
      else "The VM has to migrate now, which this maintenance did not plan. Try again"
  check (alive vm && alive vmi && meta vm "uid" == txt vmRef ["uid"] && txt vmRef ["name"] == name && meta vmi "uid" == txt r ["uid"]) "Changed VM identity"
  let status = field vmi "status"
      previous = field status "migrationState"
  check
    ( active vmi
        && txt status ["nodeName"] == node
        && field status "evacuationNodeName" == Null
        && (previous == Null || field previous "completed" == Bool True)
        && all (\v -> annotation v lockKey == "") [vm, vmi]
    )
    "KubeVirt did not confirm a stable guest"
  states <- optional (at vmi ["status", "volumeStatus"])
  check (all ((== Null) . flip field "hotplugVolume") states) "Unplug the hotplugged volumes of the VM, or move it through KubeVirt"
  _ <- checkLauncher cfg (ns, name, meta vmi "uid") vm vmi node p []
  pure (vm, vmi)

-- A change of the VirtualMachine that its running instance lacks.
awaitsRestart :: Value -> Bool
awaitsRestart vm = case fromJSON @[Value] (at vm ["status", "conditions"]) of
  Success cs -> any (\c -> txt c ["type"] == "RestartRequired" && txt c ["status"] == "True") cs
  _ -> False

-- The guest of the VirtualMachine that the launcher's lineage names runs
-- again in this launcher, on the launcher's worker.
restarted :: Server -> Value -> IO Bool
restarted cfg p = fmap (either (const False) id) . try @IOException $ do
  let ns = meta p "namespace"
      name = annotation p "kubevirt.io/domain"
  check (launcher p && ns `elem` cfg.kubevirtNamespaces && validName ns && validName name) "Not the launcher of a guest"
  r <- owner "kubevirt.io/v1" "VirtualMachineInstance" p
  vmi <- get cfg (base ns <> "virtualmachineinstances/" <> name)
  vmRef <- owner "kubevirt.io/v1" "VirtualMachine" vmi
  pure
    ( active p
        && active vmi
        && txt r ["name"] == name
        && txt r ["uid"] == meta vmi "uid"
        && label p "kubevirt.io/created-by" == meta vmi "uid"
        && txt vmRef ["name"] == name
        && txt vmi ["status", "nodeName"] == scheduled p
        && at vmi ["status", "activePods", Key.fromText (meta p "uid")] == String (scheduled p)
    )

-- Every running guest on the workers takes part: it migrates, or the
-- caller judges its launcher with the other residents. A guest that
-- migrates onto them has neither.
inventory :: Server -> [Value] -> [Guest] -> IO ()
inventory cfg nodes guests = forM_ (nub cfg.kubevirtNamespaces) $ \ns -> do
  vmis <- passing (get cfg (base ns <> "virtualmachineinstances")) >>= items "VirtualMachineInstanceList"
  forM_ vmis $ \v -> do
    let names = map (flip meta "name") nodes
        arriving = txt v ["status", "migrationState", "targetNode"] `elem` names && at v ["status", "migrationState", "completed"] /= Bool True
    when arriving (check (any (\g -> g.vmiUID == meta v "uid" && g.namespace == ns) guests) "Unaccounted VMI on the worker")

owned :: [Guest] -> Value -> Bool
owned gs pod = any (\g -> meta pod "uid" `elem` (g.launcherUID : g.attachments)) gs

request :: Guest -> Value
request g =
  object
    [ "apiVersion" .= String "kubevirt.io/v1",
      "kind" .= String "VirtualMachineInstanceMigration",
      "metadata" .= object ["name" .= g.job, "namespace" .= g.namespace, "annotations" .= object [lockKey .= g.job]],
      "spec" .= object ["vmiName" .= g.name, "addedNodeSelector" .= object ["kubernetes.io/hostname" .= g.target]]
    ]

readJob :: Guest -> Value -> IO Text
readJob g v = do
  check
    ( alive v
        && meta v "name" == g.job
        && meta v "namespace" == g.namespace
        && annotation v lockKey == g.job
        && txt v ["spec", "vmiName"] == g.name
        && at v ["spec", "addedNodeSelector"] == at (request g) ["spec", "addedNodeSelector"]
        && at v ["spec", "sendTo"] == Null
        && at v ["spec", "receive"] == Null
    )
    "Unverified migration request"
  pure (meta v "uid")

-- Only the request which holds the CAS transition into Submitting may
-- POST. On an ambiguous result read back its reserved name, never re-POST.
submit :: Server -> Guest -> IO Guest
submit cfg g = do
  (code, v) <- api cfg "POST" (jobs g) (request g)
  -- Only an authoritative rejection proves at once that this request did not
  -- start a move. A missing object proves it once the POST can no longer
  -- arrive.
  let rejected =
        txt v ["kind"] == "Status"
          && txt v ["apiVersion"] == "v1"
          && txt v ["status"] == "Failure"
          && field v "code" == toJSON code
          && (code, txt v ["reason"]) `elem` [(400, "BadRequest"), (401, "Unauthorized"), (403, "Forbidden"), (422, "Invalid"), (429, "TooManyRequests")]
  if rejected
    then pure g {progress = Denied code}
    else do
      check (code == 201) ("Unconfirmed migration creation, HTTP " ++ show code)
      uid <- readJob g v
      pure g {progress = InFlight uid}

-- The migration's UID and phase, unless its object is gone. Deleting it makes
-- KubeVirt abort the migration, and the object stays until that is done.
findJob :: Server -> Guest -> IO (Maybe (Text, Text))
findJob cfg g = do
  let path = jobs g <> "/" <> g.job
  (code, obj) <- api cfg "GET" path Null
  if code == 404 && txt obj ["details", "name"] == g.job
    then pure Nothing
    else do
      check (code == 200) ("GET " ++ T.unpack path ++ " failed with " ++ show code)
      when (at obj ["metadata", "deletionTimestamp"] /= Null) (transient "Waiting for KubeVirt to abort a deleted live migration")
      uid <- readJob g obj
      pure (Just (uid, txt obj ["status", "phase"]))

-- Whether the guest's instance has ended, so that nothing can move it.
ended :: Server -> Guest -> IO Bool
ended cfg g = do
  vmi <- readLock cfg g (vmiPath g)
  pure (meta vmi "uid" /= g.vmiUID || txt vmi ["status", "phase"] `elem` ["Succeeded", "Failed"])

-- The migration with this UID, which has failed, is gone or was never
-- created, cannot move the guest any more. An instance that has ended has to
-- lose its lock, which keeps KubeVirt from starting the guest again.
settled :: Server -> Guest -> Text -> IO ()
settled cfg g uid = do
  over <- ended cfg g
  unless over $ do
    (_, vmi) <- readPair cfg g
    let m = at vmi ["status", "migrationState"]
        returned = txt vmi ["status", "nodeName"] /= g.source || txt m ["migrationUid"] /= uid || field m "failed" == Bool True
    -- KubeVirt leaves the state of an earlier migration until the target Pod
    -- of the next one is Ready.
    check (active vmi && (m == Null || (field m "completed" == Bool True && returned))) "The guest has not settled after its cancelled migration"

arrived :: Server -> Guest -> [Value] -> [Value] -> Text -> IO Guest
arrived cfg g nodes pods uid = do
  (vm, vmi) <- readPair cfg g
  let status = field vmi "status"
      m = field status "migrationState"
  check
    ( all (\x -> annotation x lockKey == g.job) [vm, vmi]
        && active vmi
        && txt status ["nodeName"] == g.target
        && txt m ["migrationUid"] == uid
        && field m "completed" == Bool True
        && field m "failed" /= Bool True
        && field m "abortRequested" /= Bool True
        && txt m ["abortStatus"] == ""
        && txt m ["failureReason"] == ""
        && txt m ["sourceNode"] == g.source
        && txt m ["sourcePod"] `elem` ["", g.launcher]
        && txt m ["targetNode"] == g.target
    )
    "Waiting for an unambiguous live handoff"
  Just dest <- pure (find ((== g.targetUID) . flip meta "uid") nodes)
  ok <- available dest
  check (ok && meta dest "name" == g.target) "Missing KubeVirt destination"
  forM_ (filter (owned [g]) pods) $ \p -> do
    done <- retained cfg p
    check (done && meta p "uid" == g.launcherUID && meta p "name" == g.launcher && scheduled p == g.source && txt m ["sourcePod"] == g.launcher) "Source launcher or attachment still exists"
  let belongs p = meta p "name" == txt m ["targetPod"] && meta p "namespace" == g.namespace && label p "kubevirt.io/created-by" == g.vmiUID
  [target] <- pure (filter belongs pods)
  check (meta target "name" == txt m ["targetPod"] && label target "kubevirt.io/migrationJobUID" == uid) "Unverified migration target"
  ids <- checkLauncher cfg (instanceOf g) vm vmi g.target target pods
  check ((null ids && null g.attachments) || (not (null g.attachments) && ids == [txt m ["targetAttachmentPodUID"]])) "Unknown attachment handoff"
  pure g {progress = Arrived uid (meta target "uid") ids}

validate :: Server -> Guest -> [Value] -> [Value] -> IO ()
validate cfg g nodes pods = case g.progress of
  Arrived uid _ _ -> do
    found <- findJob cfg g
    check (found == Just (uid, "Succeeded")) "Lost migration proof"
    receipt <- arrived cfg g nodes pods uid
    check (receipt == g) "Migration target changed"
  _ -> fail "Unfinished migration"

complete :: Guest -> Bool
complete g = case g.progress of Arrived {} -> True; _ -> False

outstanding :: Guest -> Bool
outstanding g = not (complete g) && g.progress /= Abandoned

advance :: Server -> Bool -> Guest -> [Value] -> [Value] -> Value -> IO () -> (Value -> Guest -> IO Value) -> IO Reply
advance cfg cancelling g nodes pods lock fence save = do
  let persist v = save lock v >> pure (Waiting "Recorded live migration progress")
      abandon = persist g {progress = Abandoned}
      target = do
        Just n <- pure (find ((== g.targetUID) . flip meta "uid") nodes)
        usable <- available n
        check (usable && meta n "name" == g.target && label n "kubernetes.io/hostname" == g.target) "Lost migration destination"
      observe expected =
        findJob cfg g >>= \case
          Nothing
            | cancelling -> settled cfg g expected >> abandon
            | otherwise -> fail "The live migration was deleted"
          Just (uid, _) | uid /= expected -> fail "Migration object was replaced"
          Just (uid, "Succeeded") -> do
            checked <- try @IOException (arrived cfg g nodes pods uid)
            case checked of
              Right receipt -> persist receipt
              Left e -> do
                over <- if cancelling then ended cfg g else pure False
                if over then abandon else pure (Waiting (displayException e))
          Just (uid, "Failed")
            | cancelling -> settled cfg g uid >> abandon
            | otherwise -> fail "Live migration failed. Verify the source before recovering"
          Just _ -> pure (Waiting "Waiting for KubeVirt live migration")
  case g.progress of
    Planned | cancelling -> abandon
    Planned -> persist g {progress = Pinning}
    -- Finish both conditional pins before abandonment. This changes the
    -- resource versions seen by any in-flight writer. A writer reading
    -- after unlock must also recheck the original turn before patching.
    Pinning | cancelling -> reserve cfg g True fence >> abandon
    Pinning -> do
      reserve cfg g False fence
      verifySource cfg g pods True
      target
      since <- getCurrentTime
      committed <- save lock g {progress = Submitting since}
      moving <- submit cfg g
      _ <- save committed moving
      case moving.progress of
        Denied code -> fail ("Migration creation denied, HTTP " ++ show code)
        _ -> pure (Waiting "Requested KubeVirt live migration")
    Denied _ | cancelling -> settled cfg g "" >> abandon
    Denied _ -> fail "Migration creation denied. Recover the original source"
    Submitting since ->
      findJob cfg g >>= \case
        Just (uid, _) -> persist g {progress = InFlight uid}
        Nothing | cancelling -> do
          now <- getCurrentTime
          if diffUTCTime now since < 90
            then pure (Waiting "Waiting for the outcome of a migration request")
            else settled cfg g "" >> abandon
        Nothing -> fail "The request for a live migration has no confirmed result"
    InFlight uid -> observe uid
    _ -> fail "Unexpected migration transition"
