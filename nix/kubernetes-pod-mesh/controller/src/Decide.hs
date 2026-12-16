{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- What a binding needs next, from one observation of the cluster.
module Decide (World (..), Verdict (..), Action (..), decide, needsProof, requestName) where

import Data.Aeson (toJSON)
import Data.List (find, nub, partition, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Objects
import Types

data World = World
  { now :: UTCTime,
    template :: Maybe Template,
    -- | UID of the live namespace, nothing when there is none.
    namespace :: Maybe Text,
    -- | The other bindings, and the services of all templates.
    others :: [Binding],
    services :: Map Text Text,
    -- | Whether the API server applies the policies of the template's declaration.
    proven :: Bool,
    -- | Complete observations, nothing while they are not available.
    pods :: Maybe [Pod],
    requests :: Maybe [Request],
    -- | The last deployments, each as "<declaration> <token>".
    tokens :: [Text]
  }

data Action
  = Create Pod Text Text
  | Cancel Request
  | Finalize
  deriving (Show)

data Verdict = Verdict {status :: Status, actions :: [Action], wake :: Maybe NominalDiffTime}

requestName :: Pod -> Text
requestName p = "pod-mesh-" <> p.uid

-- What a Pod got when it was created. Peers and firewalls are not a part:
-- they change in running Pods.
approve :: Template -> Binding -> Approval
approve t b =
  Approval
    { generation = b.generation,
      revision =
        digest
          ( [toJSON b.uid, toJSON s.serviceID, toJSON s.shared, toJSON s.readinessGate, toJSON s.dns, toJSON s.resolver, toJSON s.drainSeconds],
            (b.spec.containers, b.spec.trustContainers, b.spec.rawNetworkContainers),
            [(name, grant, Map.lookup name deliveries) | (name, grant) <- Map.toList b.spec.credentials]
          ),
      template = t.name,
      templateGeneration = s.generation,
      dns = s.dns,
      readinessGate = s.readinessGate,
      drainSeconds = s.drainSeconds,
      credentials = deliveries,
      containers = b.spec.containers,
      trustContainers = b.spec.trustContainers,
      rawNetworkContainers = b.spec.rawNetworkContainers,
      grants = b.spec.credentials
    }
  where
    s = t.spec
    deliveries = (.delivery) <$> selected t b

-- The credentials of a template that this binding receives.
selected :: Template -> Binding -> Map Text Credential
selected t b = Map.filterWithKey wanted t.spec.credentials
  where
    wanted name _ = if name == trust then not (null b.spec.trustContainers) else Map.member name b.spec.credentials

data Objection
  = -- | The right is gone.
    Denied Text Text
  | -- | The declaration does not fit together, perhaps while it is being applied.
    Inconsistent Text Text

objectionTo :: World -> Binding -> Maybe Objection
objectionTo w b = case w.template of
  Nothing -> Just (Inconsistent "TemplateMissing" ("There is no template " <> b.spec.template))
  Just t
    | w.namespace /= Just b.spec.namespaceUID -> Just (Denied "NamespaceReplaced" "The namespace is missing or has another UID")
    | not (permitted t) -> Just (Denied "NotPermitted" "The template does not allow this binding or its credentials outside the cluster declaration")
    | Just rival <- find (conflicts t) w.others -> Just (Denied "ServiceInUse" ("The template is not shared and serves the binding " <> rival.name))
    | Just name <- find (invalid t) (Map.toList b.spec.credentials) -> Just (Inconsistent "InvalidCredential" ("Check the credential " <> fst name <> " and its mountPath"))
    | paths /= nub paths -> Just (Inconsistent "InvalidCredential" "Each credential needs a directory of its own")
    | not (null b.spec.trustContainers) && not t.spec.trust -> Just (Inconsistent "NoTrust" "The template has no certificate authority to trust")
    | otherwise -> Nothing
  where
    paths = "/run/idr-mesh" : mapMaybe (.mountPath) (Map.elems b.spec.credentials)
    permitted t =
      Policy.permits
        (b.declaration /= "")
        (any (\i -> b.spec.namespace `elem` i.namespaces) t.spec.imperative)
        (any (\i -> all (`elem` i.credentials) (Map.keys b.spec.credentials)) t.spec.imperative)
        (null b.spec.rawNetworkContainers)
    invalid t (name, grant) = case Map.lookup name t.spec.credentials of
      Just c | name /= trust -> (c.delivery == "Projection") /= isJust grant.mountPath
      _ -> True
    -- Decisions come one after the other, so a service has one approved
    -- binding. Should there be two, the older one stays.
    conflicts t r =
      not t.spec.shared
        && not r.deleting
        && r.spec.namespace /= b.spec.namespace
        && Map.lookup r.spec.template w.services == Just t.spec.serviceID
        && isJust r.status.approval
        && (isNothing b.status.approval || (r.created, r.uid) < (b.created, b.uid))

-- Only a new approval needs evidence that the policies are in effect.
needsProof :: World -> Binding -> Bool
needsProof w b = not b.deleting && isNothing (objectionTo w b) && (approve <$> w.template <*> pure b) /= b.status.approval

decide :: World -> Binding -> Verdict
decide w b =
  Verdict
    { status =
        old
          { observedGeneration = if undecided then old.observedGeneration else Just b.generation,
            declaration = if undecided then old.declaration else Just (if fmap (.declaration) w.template == Just b.declaration then b.declaration else ""),
            approval,
            change,
            rotations = if Map.null rotations then Nothing else Just rotations,
            pods = counts <$ w.pods,
            conditions = Just [approved, settled]
          },
      actions = requestActions ++ [Finalize | b.deleting, Policy.finish (isJust w.pods) (replacing && any (not . (.job)) holders)],
      wake = listToMaybe (sortOn id ([2 | pending] ++ [max 1 (inconsistentFor - waited) | lingering] ++ [max 1 (diffUTCTime h.deadline w.now) | r <- Map.elems rotations, Just h <- [r.turn]]))
    }
  where
    old = b.status
    inconsistentFor = 120 :: NominalDiffTime
    previous kind = find ((== kind) . (.kind)) (fromMaybe [] old.conditions)
    waited = maybe 0 (\c -> if c.status == "Unknown" then diffUTCTime w.now c.lastTransitionTime else 0) (previous "Approved")
    objection = objectionTo w b
    wanted = (`approve` b) <$> w.template
    pending = needsProof w b && not w.proven
    -- Bootstrap changes templates and bindings one after the other. A
    -- declaration that stays broken withdraws the binding.
    lingering = case objection of
      Just (Inconsistent _ _) -> not b.deleting && waited < inconsistentFor
      _ -> False
    undecided = pending || lingering
    (approval, verdict, reason, message)
      | b.deleting = (Nothing, "False", "Deleted", "The binding is being withdrawn")
      | pending = (old.approval, "Unknown", "AdmissionPending", "Waiting until the API server applies the admission policies")
      | otherwise = case objection of
          Nothing -> (wanted, "True", "Approved", "")
          Just (Denied r m) -> (Nothing, "False", r, m)
          Just (Inconsistent r m)
            | lingering -> (old.approval, "Unknown", r, m)
            | otherwise -> (Nothing, "False", r, m)
    valid = verdict == "True"
    withdrawn = verdict == "False"

    observed = fromMaybe [] w.pods
    running = [p | p <- observed, not p.terminating, not p.finished]
    holders = [p | p <- running, fmap fst p.marked == Just b.uid]
    credentials = maybe Map.empty (`selected` b) w.template
    replacing = maybe True ((/= "None") . (.spec.onBindingChange)) w.template

    -- Replacement.
    targets = Map.fromList [(name, target) | (name, c) <- Map.toList credentials, c.onChange == "Replace", let target = expected c name]
    expected c name
      | c.generation /= "" = const (Just c.generation)
      | otherwise = \p -> (.available) <$> held name p
    outdated p = or [a == t && h.started /= "" && h.started /= t | (name, target) <- Map.toList targets, Just h <- [held name p], let a = h.available, Just t <- [target p], t /= ""]
    -- Their worker has not received the credential. A successor could get
    -- the previous one again, so they wait.
    awaiting = [p | valid, p <- running, (name, c) <- Map.toList credentials, c.onChange == "Replace", c.generation /= "", Just h <- [held name p], h.available /= c.generation]
    -- Admission chose workers of an earlier template. Once its worker
    -- implements the current one, a restarted kubelet stops the Pod at once,
    -- outside its disruption budget, and no drain finds a worker for it.
    behind p = Map.lookup (nodeLabel b.spec.template) p.selector /= fmap (.templateGeneration) approval
    -- Nothing ran yet, and it would wait for good.
    stranded p = not p.scheduled && behind p
    -- A Job's Pod ends by itself and keeps what it started with. Rights that
    -- are gone end at once at its worker.
    stale = [p | p <- outOfDate, not p.job || stranded p]
    leftovers = [p | p <- outOfDate, p.job, not (stranded p)]
    outOfDate
      | isNothing w.pods = []
      | withdrawn = if replacing then holders else []
      | valid =
          [ p
          | p <- running,
            (replacing && (p.marked /= fmap (\a -> (b.uid, a.revision)) approval || behind p || p.revoked))
              || (maybe False ((== "Replace") . (.spec.onAddressChange)) w.template && maybe False (.addressChanged) (reportOf p))
              || outdated p
              || stranded p
              || (isJust p.marked && any (`notElem` b.spec.rawNetworkContainers) p.raw)
          ]
      | otherwise = []
    mode :: Pod -> Text
    -- A restored binding cannot reattach a revoked Pod. A normal replacement
    -- would wait forever for the workload to have all replicas Ready.
    mode p = if withdrawn || stranded p || p.revoked then "Evict" else "Replace"
    -- With the workload, which outlives the Pod that a request names.
    purpose p = digest (mode p, (.revision) <$> approval, [(name, target p) | (name, target) <- Map.toList targets], maybe False (.addressChanged) (reportOf p)) <> "/" <> p.owner
    mine = [r | r <- fromMaybe [] w.requests, r.owner == b.uid]
    -- Let maintenance finish a request that it began. The Pod may terminate
    -- before the request says so.
    begun r = r.stage `elem` ["Evicting", "Replacing"] || any (\p -> p.uid == r.podUID && p.terminating) observed
    (kept, obsolete) = partition (\r -> r.stage /= "Done" && (begun r || (not (oldRefusal r) && any (\p -> p.uid == r.podUID && r.generation == purpose p) stale))) mine
    -- What stood in the way may be gone. Without the request, its Pod is a
    -- candidate again. The periodic look at all bindings comes back here.
    oldRefusal :: Request -> Bool
    oldRefusal r = r.stage == "Refused" && maybe False (\t -> diffUTCTime w.now t > 600) r.created
    turns = mapMaybe (.turn) (Map.elems rotations)
    active = [r | r <- kept, r.stage /= "Refused"]
    busyOwners = [T.takeWhileEnd (/= '/') r.generation | r <- active]
    candidates = sortOn (\p -> (p.ready, p.name)) [p | p <- stale, p.uid `notElem` map (.podUID) mine]
    -- One Pod of each workload at a time.
    next = Map.elems (Map.fromListWith (\_ first -> first) [(p.owner, p) | p <- candidates])
    observedBoth = isJust w.requests && isJust w.pods
    requestActions =
      [Cancel r | not undecided, observedBoth, r <- obsolete]
        ++ [Create p (mode p) (purpose p) | p <- next, Policy.replace (not undecided) observedBoth (not (null turns)) (p.owner `elem` busyOwners)]

    -- Reload.
    rotations
      | undecided || isNothing w.pods = rotationsOf old
      | valid = Map.mapMaybeWithKey (\name c -> rotate w b name c (not (null active)) holders (Map.lookup name (rotationsOf old))) (Map.filter ((== "Reload") . (.onChange)) credentials)
      | otherwise = Map.empty

    identity = digest (withdrawn, if withdrawn then Nothing else (.revision) <$> approval, [(name, c.generation) | (name, c) <- Map.toList credentials])
    change
      | undecided || isNothing w.pods = old.change
      | Just c <- old.change, c.id == identity, null stale || not c.synchronous = old.change
      | otherwise = Just (Change identity synchronous (maybe w.now (\c -> if c.id == identity then c.since else w.now) old.change))
    synchronous = case b.spec.wait of
      "Always" -> True
      "Never" -> False
      _ -> all ((<= 60) . (.grace)) stale

    counts = Counts (length holders) (length (filter (.ready) holders)) (length stale) (length [r | r <- kept, r.stage `elem` ["Blocked", "Refused"]])
    stopped = [(name, f) | (name, r) <- Map.toList rotations, Just f <- [r.failure]]
    unfinished = [name | (name, r) <- Map.toList rotations, r.phase /= "Settled"]
    describe r = fromMaybe r.podUID (lookup r.podUID [(p.uid, p.name) | p <- observed]) <> ": " <> r.reason <> " " <> r.message
    (settledStatus, settledReason, settledMessage)
      | not valid && not b.deleting && not withdrawn = ("False", "NotApproved", message)
      | isNothing w.pods || (isNothing w.requests && not (null stale)) = ("Unknown", "Observing", "Waiting for a complete view of the Pods and their replacements")
      | r : _ <- [r | r <- kept, r.stage == "Refused"] = ("False", "ReplacementRefused", describe r)
      | (name, f) : _ <- stopped = ("False", if maybe False ((== "Paused") . (.phase)) (Map.lookup name rotations) then "RotationPaused" else "ReloadFailed", name <> " in Pod " <> f.podName <> ": " <> f.message)
      | r : _ <- [r | r <- kept, r.stage == "Blocked"] = ("False", "ReplacementBlocked", describe r)
      | not (null stale) = ("False", "Replacing", T.pack (show (length stale)) <> " Pods are out of date")
      | not (null active) = ("False", "Replacing", "The last replacements are starting")
      | not (null awaiting) = ("False", "Distributing", "Workers wait for the new credential")
      | not (null unfinished) = ("False", "Reloading", T.intercalate ", " unfinished)
      | otherwise = ("True", "Settled", if null leftovers then "" else T.pack (show (length leftovers)) <> " Pods of Jobs keep the earlier binding until they finish")
    approved = condition "Approved" verdict reason message
    settled = condition "Settled" settledStatus settledReason (T.take 2048 settledMessage)
    condition kind status' reason' message' =
      Condition
        { kind,
          status = status',
          reason = reason',
          message = message',
          observedGeneration = b.generation,
          lastTransitionTime = case previous kind of
            Just c | c.status == status' -> c.lastTransitionTime
            _ -> w.now
        }
    reportOf p = if fmap fst p.marked == Just b.uid then p.report >>= \r -> if r.binding == b.uid then Just r else Nothing else Nothing
    held name p = reportOf p >>= Map.lookup name . (.credentials)

-- One credential's reload in the running Pods of a binding.
rotate :: World -> Binding -> Text -> Credential -> Bool -> [Pod] -> Maybe Rotation -> Maybe Rotation
rotate w b name c replacing holders previous = case target of
  "" -> previous
  _ | null users && isNothing previous -> Just (start {phase = "Settled"})
  _ -> Just (advance (fromMaybe start (previous >>= \r -> if r.generation == target then Just r else Nothing)))
  where
    users = [(p, h) | p <- holders, Just r <- [p.report], r.binding == b.uid, Just h <- [Map.lookup name r.credentials]]
    passed = maybe [] (\r -> r.generation : fromMaybe [] r.superseded) previous
    current = maybe "" (.generation) previous
    -- Workers see a new version of a native Secret one after the other. One
    -- that replaced a version we know of is newer, unless all agree on it.
    target
      | c.generation /= "" = c.generation
      | otherwise = case nub [h.available | (_, h) <- users, h.available /= ""] of
          [single] -> single
          seen -> fromMaybe current (find (`notElem` passed) seen)
    start = Rotation target (if c.coordinated then "Rolling" else "Independent") newAttempt (if null passed then Nothing else Just (take 8 (filter (/= target) passed))) Nothing Nothing
    newAttempt = T.take 16 (digest (b.uid, name, target, w.now))
    done h = h.projected == target && (h.result `elem` ["Notified", "Verified"] || (h.result == "Current" && h.started == target))
    (settled, pending) = partition (done . snd) users
    failures r = [(p, h) | (p, h) <- pending, h.result == "Failed", h.projected == target, h.attempt == r.attempt || (not c.coordinated && h.attempt == "")]
    failureOf p why = Failure p.uid p.name why (nub [q.revision | q <- holders]) (T.intercalate "\n" w.tokens)
    -- The same declaration, deployed again.
    retried f = or [id' == id'' && id' /= "" && token /= token' | (one, two) <- zip (T.splitOn "\n" f.retry ++ repeat "") w.tokens, let (id', token) = T.breakOn " " one, let (id'', token') = T.breakOn " " two]

    advance r
      | null pending && (not c.coordinated || isNothing r.failure) = r {phase = "Settled", turn = Nothing, failure = Nothing}
      | not c.coordinated = case (r.failure, failures r) of
          (Just f, _ : _) | retried f -> r {phase = "Independent", attempt = newAttempt, failure = Nothing}
          (_, (p, _) : _) -> r {phase = "Independent", failure = Just (failureOf p "The reload failed or its check never succeeded")}
          _ -> r {phase = "Independent", failure = Nothing}
      | Just f <- r.failure = stoppedBy f r
      | Just h <- r.turn = case outcome r h of
          (o, why, p) -> case Policy.settle o of
            Held -> r
            Free -> grant (Policy.settle o) r {turn = Nothing}
            Stopped -> r {phase = "Paused", turn = Nothing, failure = Just (failureOf p why)}
      | otherwise = grant Free r

    outcome r h = case find ((== h.podUID) . (.uid) . fst) users of
      Nothing
        -- A Pod whose worker forgot the report is still there.
        | Just p <- find ((== h.podUID) . (.uid)) holders -> (if late then Expired else Waiting, silence, p)
        | otherwise -> (Gone, "", lost)
      Just (p, u)
        | done u -> (Succeeded, "", p)
        | u.result == "Failed" && u.attempt == r.attempt -> (Failed, "The reload failed or its check never succeeded", p)
        | late -> (Expired, silence, p)
        | otherwise -> (Waiting, "", p)
      where
        late = w.now > h.deadline
        silence = "The worker did not report a result in time"
        lost = Pod h.podName h.podUID "" "" False True False True False Map.empty 0 Nothing [] False Nothing

    stoppedBy f r = case Policy.resume verified again replaced of
      Stopped -> r {phase = "Paused", failure = Just (renew f)}
      Held -> r
      Free
        | verified -> grant Free r {failure = Nothing}
        | again -> case find ((== f.podUID) . (.uid) . fst) pending of
            Just (p, _) | not replacing -> hold p r {failure = Nothing, attempt = newAttempt}
            _ -> grant Free r {failure = Nothing, attempt = newAttempt}
        | otherwise -> r {phase = "Settled", failure = Nothing}
      where
        verified = any (\(p, h) -> p.uid == f.podUID && done h) users
        again = retried f
        replaced = not (null holders) && length users == length holders && null pending && all ((`notElem` f.revisions) . (.revision)) holders
    -- Deploying something else does not retry. Its next repetition does.
    renew :: Objects.Failure -> Objects.Failure
    renew f = Failure f.podUID f.podName f.message f.revisions (T.intercalate "\n" w.tokens)

    hold p r = r {phase = "Rolling", turn = Just (Holder p.uid p.name (addUTCTime (fromInteger c.timeoutSeconds + 60) w.now))}
    grant t r
      | null pending = r {phase = "Settled", turn = Nothing}
      | p : _ <- grantable, Policy.grant t (all ((.ready) . fst) settled && not replacing) True = hold p r
      | otherwise = r {phase = "Rolling", turn = Nothing}
    -- A worker that has not received the credential yet cannot reload it.
    -- Kubelet updates the files of a native Secret by itself, up to minutes
    -- after the API server has it.
    grantable = sortOn (\p -> (not p.ready, p.name)) [p | (p, h) <- pending, h.available == target, c.generation /= "" || h.projected == target]
