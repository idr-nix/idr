{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Replace one Pod through the eviction API. A record in the cluster's
-- maintenance lock excludes worker drains and survives this process.
module Replace (Purpose (..), Reason, Halt (..), Request (..), Outcome (..), Assessment (..), assess, restart, begin, settle, held, requestOf, requests, report, readPod, offered) where

import API
import Control.Exception (Exception, IOException, displayException, handle, throwIO, try)
import Control.Monad (unless, when)
import Controller
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.Foldable (for_, toList)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time
import GHC.Generics (Generic)
import Isolation
import MAlonzo.Code.ForeignPolicy qualified as Kernel
import Metrics
import Placement
import Protocol hiding (Request (..))
import Providers qualified
import Volumes qualified

data Purpose
  = -- The initial rollout. Every safeguard applies.
    Rollout
  | -- An exception is gone. The Pod has to stop.
    Revocation
  | -- Another controller asks for a replacement.
    Requested
  | -- Another controller withdrew what the Pod relies on.
    Withdrawal
  | -- A worker drain moved a standalone Pod and asks its publisher for it again.
    Moved
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Reason
  = AdmissionRejected
  | CustomOwner
  | DisruptionBudget
  | JobStarted
  | Lock
  | NotReady
  | Placement
  | Revision
  | StandalonePod
  | Storage
  | Unauthorized
  | VirtualMachine
  deriving (Eq, Ord, Show)

-- Final reasons need a person. The others are checked again.
data Halt = Halt {final :: Bool, reason :: Reason, message :: Text} deriving (Show)

instance Exception Halt

blocked, refused :: Reason -> Text -> IO a
blocked r = throwIO . Halt False r
refused r = throwIO . Halt True r

-- A replacement checks a volume that is not settled yet again, like any other
-- blocked one.
judged :: IO a -> IO (Either IOException a)
judged = try . handle (\(Transient why) -> fail why)

data Request = Request {live :: Value, purpose :: Purpose}

requestOf :: Value -> Request
requestOf v = Request v $ case (txt v ["spec", "requester"], txt v ["spec", "mode"]) of
  (requester, _) | requester == drainRequester -> Moved
  ("isolation", "Evict") -> Revocation
  ("isolation", _) -> Rollout
  (_, "Evict") -> Withdrawal
  _ -> Requested

requests :: Server -> IO [Request]
requests cfg = map requestOf <$> (get cfg "/apis/idr.io/v1/podreplacements" >>= items "PodReplacementList")

requestPath :: Text -> Text -> Text
requestPath ns name = "/apis/idr.io/v1/namespaces/" <> ns <> "/podreplacements/" <> name

-- A requester can delete its request at any time.
report :: Server -> Value -> Text -> Text -> Text -> Text -> IO ()
report cfg request phase why message successor = do
  let status = object ["phase" .= phase, "reason" .= why, "message" .= T.take 1000 message, "replacementUID" .= successor]
  unless (at request ["status"] == status) $ do
    (code, _) <- api cfg "PATCH" (requestPath (meta request "namespace") (meta request "name") <> "/status") (object ["metadata" .= object ["uid" .= meta request "uid"], "status" .= status])
    check (code `elem` [200, 404, 409]) ("Cannot report a Pod replacement: HTTP " ++ show code)

readPod :: Server -> Text -> Text -> IO (Maybe Value)
readPod cfg ns name = readOptional cfg ("/api/v1/namespaces/" <> ns <> "/pods/" <> name) name

readOptional :: Server -> Text -> Text -> IO (Maybe Value)
readOptional cfg path name = do
  (code, v) <- api cfg "GET" path Null
  if
    | code == 200 -> pure (Just v)
    | code == 404 && txt v ["details", "name"] == name -> pure Nothing
    | otherwise -> fail ("Cannot read " ++ T.unpack path ++ ": HTTP " ++ show code)

-- Everything the operation needs after a restart.
data Active = Active
  { request, requestUID, namespace, pod, podUID :: Text,
    purpose :: Purpose,
    -- Empty for a standalone Pod, which keeps its name.
    ownerUID :: Text,
    -- The API path of a supported controller.
    manager :: Maybe Text,
    before :: [Text],
    evidence :: Maybe Volumes.Evidence,
    -- The revision that a locked StatefulSet has to bring back.
    locked :: Maybe Text,
    sent :: Bool,
    -- When the original was first seen gone.
    gone :: Maybe UTCTime,
    policy :: Text,
    since :: UTCTime
  }
  deriving (Generic, FromJSON, ToJSON)

held :: Value -> IO (Maybe Active)
held lock = case txt lock ["data", "replacement"] of
  "" -> pure Nothing
  raw -> Just <$> decodeIO (T.encodeUtf8 raw)

-- Nothing if someone else changed the lock.
hold :: Server -> Value -> Maybe Active -> IO (Maybe Value)
hold cfg lock next = do
  (code, new) <- patch cfg lockPath lock [] ["data" .= object ["replacement" .= fmap (T.decodeUtf8 . bytes) next]]
  if code == 409
    then pure Nothing
    else do
      check (code == 200 && meta new "uid" == meta lock "uid") "Cannot record the Pod replacement"
      pure (Just new)

-- What to evict, and how to recognize its successor.
data Assessment = Assessment {source :: Value, controller :: Text, proof :: Maybe Volumes.Evidence, location, guarded :: Maybe Text, surges :: Bool}

data Managed = Managed {template, complete :: Value, path :: Maybe Text, revisions :: Maybe (Text, Bool), surging :: Bool}

array :: Value -> [Key] -> [Value]
array v ks = case at v ks of
  Array xs -> toList xs
  _ -> []

controllerUID :: Value -> Text
controllerUID p = case [o | o <- array p ["metadata", "ownerReferences"], at o ["controller"] == Bool True] of
  [o] -> txt o ["uid"]
  _ -> ""

-- All checks that precede an eviction. Throws Halt with the reason not to
-- proceed. Anything uncertain is a failure, not a verdict.
assess :: Server -> Policy -> World -> Purpose -> Value -> IO Assessment
assess cfg policy world purpose p = do
  let ns = meta p "namespace"
      name = meta p "name"
      spec = at p ["spec"]
      -- Availability and succession do not hold back a withdrawal.
      careful = purpose `elem` [Rollout, Requested]
      prefix = "/apis/apps/v1/namespaces/" <> ns <> "/"
  check (validName ns && validName name) "Invalid Pod name"
  when (at p ["metadata", "deletionTimestamp"] /= Null) (blocked NotReady "The Pod is already terminating")
  when (launcher p) (refused VirtualMachine "Migrate or restart the virtual machine through KubeVirt")
  when (excepted policy p) (refused VirtualMachine "The virtual machine uses this volume. Unplug it or restart the machine through KubeVirt.")
  when (at p ["metadata", "annotations", "kubernetes.io/config.mirror"] /= Null) (refused StandalonePod "The worker's own configuration declares this static Pod")
  managed <- case array p ["metadata", "ownerReferences"] of
    [] -> do
      when careful (available cfg ns name (meta p "uid"))
      pure Nothing
    [o] | at o ["controller"] == Bool True && validName (txt o ["name"]) -> do
      let owned path = do
            v <- readOptional cfg path (txt o ["name"]) >>= maybe (blocked NotReady "The Pod's controller is gone") pure
            unless (alive v && meta v "uid" == txt o ["uid"]) (blocked NotReady "The Pod's controller was replaced or is terminating")
            pure v
          within plural = prefix <> plural <> "/" <> txt o ["name"]
          number v ks = case at v ks of Number n -> n; _ -> 0
          settledAt v = at v ["status", "observedGeneration"] == at v ["metadata", "generation"]
      Just <$> case (txt o ["apiVersion"], txt o ["kind"]) of
        ("apps/v1", "ReplicaSet") -> do
          v <- owned (within "replicasets")
          when careful $ do
            unless (settledAt v && number v ["spec", "replicas"] > 0 && number v ["status", "readyReplicas"] == number v ["spec", "replicas"]) (blocked NotReady "Not all replicas are Ready")
            for_ [d | d <- array v ["metadata", "ownerReferences"], txt d ["kind"] == "Deployment", txt d ["apiVersion"] == "apps/v1"] $ \d -> do
              deployment <- get cfg (prefix <> "deployments/" <> txt d ["name"])
              let wanted = number deployment ["spec", "replicas"]
              unless (meta deployment "uid" == txt d ["uid"] && settledAt deployment && all ((== wanted) . number deployment) [["status", "updatedReplicas"], ["status", "readyReplicas"], ["status", "replicas"]]) (blocked NotReady "The Deployment has not finished its own rollout")
          pure (Managed (at v ["spec", "template"]) (completed v) (Just (within "replicasets")) Nothing False)
        ("apps/v1", "StatefulSet") -> do
          v <- owned (within "statefulsets")
          let revision = txt v ["status", "updateRevision"]
              manual = txt v ["spec", "updateStrategy", "type"] == "OnDelete"
          when careful $ do
            unless (settledAt v && number v ["spec", "replicas"] > 0 && number v ["status", "readyReplicas"] == number v ["spec", "replicas"]) (blocked NotReady "Not all replicas are Ready")
            current <- matchesRevision cfg prefix v revision p
            unless current (blocked Revision "The Pod does not run the StatefulSet's desired revision. Finish that update first.")
          pure (Managed (at v ["spec", "template"]) (completed v) (Just (within "statefulsets")) (if careful then Just (revision, manual) else Nothing) False)
        ("apps/v1", "DaemonSet") -> do
          v <- owned (within "daemonsets")
          let desired = number v ["status", "desiredNumberScheduled"]
          when careful $
            unless (settledAt v && all ((== desired) . number v) [["status", "updatedNumberScheduled"], ["status", "numberReady"]]) (blocked NotReady "Not all Pods of the DaemonSet are updated and Ready")
          pure (Managed (at v ["spec", "template"]) (completed v) (Just (within "daemonsets")) Nothing (at v ["spec", "updateStrategy", "rollingUpdate", "maxSurge"] `notElem` [Null, Number 0, String "0%"]))
        ("batch/v1", "Job") | purpose /= Withdrawal || scheduled p /= "" -> refused JobStarted "A Pod of this Job exists, so a task may have started. Let the Job finish or replace it yourself."
        (version, kind')
          | careful -> do
              let (group, _) = T.breakOn "/" version
              case [r | (g, r, k) <- Map.findWithDefault [] ns policy.owners, g == group, k == kind'] of
                [resource] -> do
                  v <- owned ("/apis/" <> version <> "/namespaces/" <> ns <> "/" <> resource <> "/" <> txt o ["name"])
                  unless (txt v ["kind"] == kind') (blocked NotReady "Unexpected kind of controller")
                  let replicas = filter ((== txt o ["uid"]) . controllerUID) world.pods
                  unless (all (\r -> alive r && condition r) replicas) (blocked NotReady "Not all Pods of the controller are Ready")
                  -- No generic way leads to the template of a custom kind.
                  pure (Managed p p Nothing Nothing False)
                _ -> refused CustomOwner ("Nobody vouched that " <> kind' <> " safely recreates evicted Pods")
          | otherwise -> pure (Managed p p Nothing Nothing False)
    _ -> refused CustomOwner "The Pod has no unique managing controller"
  let template = maybe p (.template) managed
      complete = maybe p (.complete) managed
      daemonSet = any ((== "DaemonSet") . flip txt ["kind"]) (array p ["metadata", "ownerReferences"])
      volumes v = array v ["spec", "volumes"]
      disposable v = txt v ["metadata", "annotations", "idr.io/disposable-empty-dir"] == "true"
      -- The administrator vouches for what the DaemonSet leaves in these paths.
      declared = case array p ["metadata", "ownerReferences"] of
        [o] | daemonSet -> Map.findWithDefault Map.empty (ns <> "/" <> txt o ["name"]) cfg.managedDaemonSets
        _ -> Map.empty
      trustedPaths = not (Map.null declared) && all (Providers.exactPaths declared . volumes) [template, p]
      known = all (volumeKnown cfg {storageClasses = if careful then cfg.storageClasses else Map.insert "" "" cfg.storageClasses} p daemonSet trustedPaths) (volumes p)
      -- A Pod without a worker has written nothing yet.
      local = scheduled p /= "" && any ((/= Null) . flip field "emptyDir") (volumes p)
  unless (Kernel.evict True known local (disposable p && disposable template)) $
    blocked Storage (if known then "The Pod has an emptyDir without idr.io/disposable-empty-dir on the template and the Pod" else "The Pod has a volume that no safeguard covers")
  evidence <-
    if not careful
      then pure Nothing
      else do
        successor <- preview cfg (Just policy) p complete >>= either (blocked AdmissionRejected) pure
        when (purpose == Rollout && not (isolatedSpec successor)) (blocked AdmissionRejected "Admission does not isolate the successor")
        -- A DaemonSet's successor belongs to the same worker.
        let place = if daemonSet then world {nodes = [n | n <- world.nodes, meta n "name" == scheduled p]} else world
        targets <- either (blocked Placement) pure (feasible place (meta p "uid") successor)
        if all ((== Null) . flip field "persistentVolumeClaim") (volumes p)
          then pure Nothing
          else do
            let handover = Volumes.Handover cfg.storageClasses cfg.ephemeralDrivers (injected (Just policy) p template) True
            result <- judged (Volumes.preflight (get cfg) handover p (Map.fromList [(meta n "name", meta n "uid") | n <- targets]))
            either (blocked Storage . T.pack . displayException) pure result
  for_ managed $ \m -> case (m.path, m.revisions) of
    (Just path, Just (_, True)) -> do
      case at spec ["terminationGracePeriodSeconds"] of
        Number seconds | seconds > 300 -> refused Lock "Stopping this Pod takes too long to keep its StatefulSet locked meanwhile"
        _ -> pure ()
      guardActive cfg path
    _ -> pure ()
  (code, reply) <- evict cfg p "?dryRun=All"
  if
    | code `elem` [200, 201] -> pure ()
    | code == 429 -> blocked DisruptionBudget (txt reply ["message"])
    | code `elem` [403, 422] -> blocked Unauthorized (txt reply ["message"])
    | code `elem` [404, 409] -> blocked NotReady "The Pod changed during the checks"
    | otherwise -> fail ("Cannot check the eviction: HTTP " ++ show code)
  check (field spec "nodeName" /= Null || isJust managed) "Unscheduled standalone Pod"
  pure
    Assessment
      { source = p,
        controller = controllerUID p,
        proof = evidence,
        location = managed >>= (.path),
        surges = maybe False (.surging) managed,
        guarded = case managed of
          Just m | Just (revision, True) <- m.revisions -> Just revision
          _ -> Nothing
      }

-- Evicting a Pod of a surging DaemonSet would leave its worker without one
-- for a while. Its own rollout starts the successor first. Admission limits
-- the controller to this annotation.
restart :: Server -> Policy -> Text -> IO ()
restart cfg policy path = do
  v <- get cfg path
  (code, reply) <- patch cfg path v [] ["spec" .= object ["template" .= object ["metadata" .= object ["annotations" .= object ["idr.io/isolation-rollout" .= T.take 16 policy.revision]]]]]
  if
    | code == 200 -> pure ()
    | code == 409 -> blocked NotReady "The DaemonSet changed during the checks"
    | code `elem` [403, 422] -> blocked Lock ("Cannot start the DaemonSet's rollout: " <> txt reply ["message"])
    | otherwise -> fail ("Cannot start the DaemonSet's rollout: HTTP " ++ show code)

-- The label alone can be edited. Compare the revision object with the live
-- template, and the Pod's containers with both.
matchesRevision :: Server -> Text -> Value -> Text -> Value -> IO Bool
matchesRevision cfg prefix manager revision p
  | not (validName revision) || txt p ["metadata", "labels", "controller-revision-hash"] /= revision = pure False
  | otherwise = do
      found <- readOptional cfg (prefix <> "controllerrevisions/" <> revision) revision
      pure $ case found of
        Nothing -> False
        Just v ->
          controllerUID v == meta manager "uid"
            && plain (at v ["data", "spec", "template"]) == plain (at manager ["spec", "template"])
            && sort (map fst (containers p)) == sort (map fst (containers (at manager ["spec", "template"])))
            -- Admission may add variables, for example for trusted CAs.
            && and [all (`elem` concat [have | (key, have) <- containers p, key == identity]) wanted | (identity, wanted) <- containers (at manager ["spec", "template"])]
  where
    plain (Object o) = Object (K.map plain (K.filterWithKey (\k v -> k /= "$patch" && v /= Null) o))
    plain (Array xs) = Array (fmap plain xs)
    plain v = v
    containers v = [(T.decodeUtf8 (bytes [at c [k] | k <- ["name", "image", "command", "args", "envFrom"]]), array c ["env"]) | c <- array v ["spec", "containers"]]

-- The publisher renews a Lease that names the standalone Pods which carry
-- its current declaration.
available :: Server -> Text -> Text -> Text -> IO ()
available cfg ns name uid =
  publisher cfg ns name uid >>= \case
    Just True -> pure ()
    Just False -> blocked NotReady "The publisher of this Pod is not running"
    Nothing -> refused StandalonePod "No current IDR declaration owns this standalone Pod"

offered :: Server -> Text -> Text -> Text -> IO Bool
offered cfg ns name uid = isJust <$> publisher cfg ns name uid

-- Take the turn, then send the eviction. False if the turn is taken.
begin :: Server -> Value -> Policy -> Request -> Assessment -> IO Bool
begin cfg lock policy req a = do
  now <- getCurrentTime
  -- A replica that appeared during the checks is no successor.
  inventory <- get cfg ("/api/v1/namespaces/" <> meta a.source "namespace" <> "/pods") >>= items "PodList"
  let same q = if T.null a.controller then meta q "name" == meta a.source "name" else controllerUID q == a.controller
      siblings = map (`meta` "uid") (filter same inventory)
      name = meta req.live "name"
      record = Active name (meta req.live "uid") (meta a.source "namespace") (meta a.source "name") (meta a.source "uid") req.purpose a.controller a.location siblings a.proof a.guarded False Nothing policy.revision now
  if not (Kernel.free (at lock ["data", "operation"] `notElem` [Null, String ""]) (txt lock ["data", "replacement"] /= ""))
    then pure False
    else
      hold cfg lock (Just record) >>= \case
        Nothing -> pure False
        Just taken -> do
          report cfg req.live "Evicting" "" "" ""
          prepared <- try $ do
            for_ ((,) <$> a.location <*> a.guarded) (fence cfg a.source)
            current <- readPolicy cfg
            unless (fmap (\p -> (p.revision, p.phase)) current == Just (policy.revision, policy.phase)) (blocked NotReady "The isolation policy changed")
          case prepared of
            Left (halt :: Halt) -> abandon cfg taken record >> throwIO halt
            Right () -> send cfg taken record a.source >> pure True

annotateLock :: Server -> Text -> Text -> Text -> IO (Int, Value)
annotateLock cfg path suffix annotation = do
  v <- get cfg path
  patch cfg (path <> suffix) v ["annotations" .= object ["idr.io/replacement-lock" .= annotation]] []

-- Admission refuses this preview only while it protects the lock.
guardActive :: Server -> Text -> IO ()
guardActive cfg path = do
  (code, reply) <- annotateLock cfg path "?dryRun=All" "probe"
  unless ("idr-isolation-probe validation=" `T.isInfixOf` txt reply ["message"]) $
    blocked Lock ("Cannot lock the StatefulSet: " <> if code == 403 then "this namespace does not allow it" else "its protection is not active")

-- The lock stops a template change between this check and the creation of
-- the successor, which would otherwise start an update nobody asked for.
fence :: Server -> Value -> (Text, Text) -> IO ()
fence cfg p (path, revision) = do
  guardActive cfg path
  (code, _) <- annotateLock cfg path "" (meta p "uid")
  unless (code == 200) (blocked Lock "The StatefulSet changed while it was locked")
  v <- get cfg path
  still <- matchesRevision cfg (T.replace "statefulsets/" "" (T.dropEnd (T.length (meta v "name")) path)) v (txt v ["status", "updateRevision"]) p
  unless (still && txt v ["status", "updateRevision"] == revision && at v ["status", "observedGeneration"] == at v ["metadata", "generation"]) $
    blocked Revision "The StatefulSet has a pending update"

unfence :: Server -> Active -> IO ()
unfence cfg a = for_ (a.manager <* a.locked) $ \path -> do
  found <- readOptional cfg path (T.takeWhileEnd (/= '/') path)
  for_ found $ \v ->
    when (txt v ["metadata", "annotations", "idr.io/replacement-lock"] == a.podUID) $ do
      (code, _) <- patch cfg path v ["annotations" .= object ["idr.io/replacement-lock" .= Null]] []
      check (code == 200) "Cannot unlock the StatefulSet"

abandon :: Server -> Value -> Active -> IO ()
abandon cfg lock a = do
  unfence cfg a
  released <- hold cfg lock Nothing
  check (isJust released) "The maintenance lock changed unexpectedly"

-- Preconditions bind the request to the Pod that was assessed. A request
-- whose reply got lost therefore never reaches a successor.
send :: Server -> Value -> Active -> Value -> IO ()
send cfg lock a p = do
  (code, reply) <- evict cfg p ""
  if
    | code `elem` [200, 201] && txt reply ["status"] == "Success" -> do
        now <- getCurrentTime
        recorded <- hold cfg lock (Just a {sent = True, since = now})
        check (isJust recorded) "The maintenance lock changed unexpectedly"
    | code == 429 -> abandon cfg lock a >> blocked DisruptionBudget (txt reply ["message"])
    | code `elem` [404, 409] -> abandon cfg lock a >> blocked NotReady "The Pod changed before its eviction"
    | code `elem` [403, 422] -> abandon cfg lock a >> blocked Unauthorized (txt reply ["message"])
    | otherwise -> fail ("Unconfirmed eviction: HTTP " ++ show code)

data Outcome = Continue | Released

-- Advance a recorded operation. It holds the turn until the successor is
-- Ready, or for a limited time if that does not happen. The incomplete
-- successor then keeps its siblings in place on its own.
settle :: Server -> Value -> Active -> IO Outcome
settle cfg lock a = do
  now <- getCurrentTime
  found <- readPod cfg a.namespace a.pod
  inventory <- get cfg ("/api/v1/namespaces/" <> a.namespace <> "/pods") >>= items "PodList"
  -- A withdrawal also applies to Pods that nobody can create again.
  awaited <- if T.null a.ownerUID then (if a.purpose `elem` [Rollout, Requested] then pure True else offered cfg a.namespace a.pod a.podUID) else pure False
  let original = [p | Just p <- [found], meta p "uid" == a.podUID]
      stopping = any ((/= Null) . flip at ["metadata", "deletionTimestamp"]) original
      successors =
        [ p
        | p <- inventory,
          meta p "uid" /= a.podUID && meta p "uid" `notElem` a.before && alive p,
          if T.null a.ownerUID then meta p "name" == a.pod else controllerUID p == a.ownerUID
        ]
      held' = diffUTCTime now a.since
      standalone = T.null a.ownerUID
      -- For a standalone Pod, this asks the publisher to create it again.
      stopping' = if awaited then "Replacing" else "Evicting"
      finished result = do
        count "idr_kubernetes_pod_replacements_total" [("purpose", T.pack (show a.purpose)), ("result", result)] 1
        observeSeconds "idr_kubernetes_pod_replacement_duration" [("purpose", T.pack (show a.purpose))] (realToFrac held')
      release = do
        unfence cfg a
        maybe Continue (const Released) <$> hold cfg lock Nothing
      tell phase why message successor = do
        request <- readOptional cfg (requestPath a.namespace a.request) a.request
        for_ request $ \v -> when (meta v "uid" == a.requestUID) (report cfg v phase why message successor)
  if
    | not a.sent && not stopping && not (null original) ->
        -- The process stopped around the request. Wait until the request
        -- can no longer arrive, then start over with all checks.
        if held' < 90 then pure Continue else tell "Pending" "" "" "" >> release
    | not (null original) && held' < 600 -> do
        tell stopping' "" "Waiting for the Pod to stop" ""
        pure Continue
    | not (null original) -> do
        -- A long termination must not block every worker's maintenance.
        -- The terminating Pod keeps its siblings in place.
        tell stopping' "" "The Pod is still stopping" ""
        release
    | Nothing <- a.gone -> do
        -- Only now does the time for a successor start.
        _ <- hold cfg lock (Just a {gone = Just now})
        pure Continue
    | a.purpose `elem` [Revocation, Withdrawal] && not awaited -> do
        rejection <- if null successors then refusal else pure Nothing
        finished (maybe "stopped" (const "rejected") rejection)
        case rejection of
          Just why -> tell "Done" (T.pack (show AdmissionRejected)) why ""
          Nothing -> tell "Done" "" "" (foldMap (`meta` "uid") (take 1 successors))
        release
    | otherwise -> do
        let returned path revision = do
              let matching = any ((== revision) . flip txt ["metadata", "labels", "controller-revision-hash"]) successors
              v <- readOptional cfg path (T.takeWhileEnd (/= '/') path)
              pure (matching || maybe True (/= a.podUID) (fmap (\x -> txt x ["metadata", "annotations", "idr.io/replacement-lock"]) v))
            waited = maybe 0 (diffUTCTime now) a.gone
        -- Waiting for readiness does not need the StatefulSet's lock.
        unlocked <- maybe (pure True) (uncurry returned) ((,) <$> a.manager <*> a.locked)
        when unlocked (unfence cfg a)
        verified <- firstM (valid successors) successors
        case verified of
          Just p -> tell "Done" "" "" (meta p "uid") >> finished "replaced" >> release
          Nothing
            | waited < 300 -> tell "Replacing" (T.pack (show NotReady)) "Waiting for a Ready successor" "" >> pure Continue
            -- The request stays open for the publisher, without the turn.
            | standalone -> do
                finished "unready"
                tell "Replacing" (T.pack (show NotReady)) "The publisher has not created a Ready Pod yet" ""
                release
            -- Also unlock a StatefulSet that cannot create its Pod. Only a
            -- change to it can help then.
            | otherwise -> do
                rejection <- if null successors then refusal else pure Nothing
                finished "unready"
                tell "Done" (T.pack (show (maybe NotReady (const AdmissionRejected) rejection))) (maybe "The successor did not become Ready. The other replicas stay in place." id rejection) ""
                release
  where
    valid _ p
      | not (condition p && txt p ["status", "phase"] == "Running") = pure False
      | a.purpose == Rollout && not (isolatedSpec p) = pure False
      | otherwise = case a.evidence of
          Nothing -> pure True
          Just proof -> do
            world <- observe cfg []
            either (const False) id <$> judged (Volumes.replacement cfg.ephemeralDrivers (get cfg) proof p (Map.fromList [(meta n "name", meta n "uid") | n <- world.nodes]) Nothing)
    firstM f = \case
      [] -> pure Nothing
      x : xs -> f x >>= \ok -> if ok then pure (Just x) else firstM f xs
    -- Why the controller cannot create the successor, if admission says so.
    refusal = case a.manager of
      Nothing -> pure Nothing
      Just path -> do
        found <- readOptional cfg path (T.takeWhileEnd (/= '/') path)
        policy <- readPolicy cfg
        case found of
          Just v
            | meta v "uid" == a.ownerUID && at v ["spec", "replicas"] /= Number 0 ->
                either Just (const Nothing) <$> preview cfg policy (object ["metadata" .= object ["namespace" .= a.namespace], "spec" .= at v ["spec", "template", "spec"]]) (completed v)
          _ -> pure Nothing
