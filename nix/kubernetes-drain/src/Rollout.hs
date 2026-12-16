{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Bring a cluster to Pod isolation, and carry out replacements that other
-- controllers request. One Pod at a time, never next to a worker drain.
module Rollout (rollout) where

import API
import Control.Concurrent (threadDelay)
import Control.Exception (displayException, throwIO, try)
import Control.Monad (forM_, forever, unless, when)
import Controller (launcher, lockPath, observe, releaseAbandoned, turnMetrics)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.Foldable (toList)
import Data.IORef
import Data.List (partition, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import IDR.Common.Log (logLine, trySync)
import Isolation
import Metrics
import Placement
import Protocol hiding (Request (..))
import Replace

data Finding = Finding {namespace, pod, owner, reason, message :: Text} deriving (Eq)

instance ToJSON Finding where
  toJSON f = object ["namespace" .= f.namespace, "pod" .= f.pod, "owner" .= f.owner, "reason" .= f.reason, "message" .= f.message]

data Verdict = Retry Finding | Manual Finding

data Memory = Memory
  { sweepAt :: UTCTime,
    planned :: Maybe Text,
    -- When each request may be tried again.
    waiting :: Map Text UTCTime,
    -- Verdicts by controller, or by Pod for one that lost its exception, with
    -- the time of the check.
    verdicts :: Map Text (UTCTime, Verdict),
    -- Jobs and CronJobs that admission keeps from creating Pods.
    stranded :: (UTCTime, [Finding]),
    verified :: Maybe (Text, Phase, UTCTime, Int),
    complaint :: String,
    -- When a held turn was last seen.
    sampled :: Maybe UTCTime
  }

rollout :: Server -> IO ()
rollout cfg = do
  now <- getCurrentTime
  memory <- newIORef (Memory now Nothing Map.empty Map.empty (addUTCTime (-86400) now, []) Nothing "" Nothing)
  -- An increase needs a sample before the first turn of each result.
  mapM_ (\r -> count "idr_kubernetes_drain_turns_total" [("result", r)] 0) ["completed", "cancelled", "refused", "abandoned", "retired", "restaged", "parked"]
  sequence_ [count "idr_kubernetes_drain_guest_restarts_total" [("namespace", ns), ("placement", p)] 0 | ns <- cfg.kubevirtNamespaces, p <- ["same-worker", "other-worker"]]
  forever $ do
    result <- trySync (tick cfg memory)
    let problem = either displayException (const "") result
    before <- (.complaint) <$> readIORef memory
    when (problem /= before && problem /= "") (logLine ("Pod replacement: " ++ problem))
    modifyIORef' memory (\m -> m {complaint = problem})
    gauges "idr_kubernetes_rollout_problem" [([], if problem == "" then 0 else 1)]
    written <- getCurrentTime
    gauges "idr_kubernetes_rollout_status_timestamp_seconds" [([], realToFrac (utcTimeToPOSIXSeconds written))]
    mapM_ flush cfg.metrics
    threadDelay (either (const 10) id result * 1000000)

-- The pause until the next step, in seconds. It leaves room for a worker
-- to take the turn between two replacements.
tick :: Server -> IORef Memory -> IO Int
tick cfg memory = do
  -- Before bootstrap installs the lock and grants, there is no turn.
  (code, found) <- api cfg "GET" lockPath Null
  let fetched = if code == 200 then Just found else Nothing
  -- A held turn that cannot be decoded fails the tick only after its work,
  -- which needs to know only whether a turn is held.
  turnKept <- trySync $ do
    -- Seconds of a phase as sampled here, at the end of each interval.
    phases <- maybe (pure []) turnMetrics fetched
    seen <- getCurrentTime
    previous <- (.sampled) <$> readIORef memory
    forM_ previous $ \before -> forM_ phases $ \p -> count "idr_kubernetes_drain_turn_phase_seconds_total" [("phase", p)] (realToFrac (diffUTCTime seen before))
    modifyIORef' memory (\m -> m {sampled = if null phases then Nothing else Just seen})
    mapM_ (releaseAbandoned cfg) fetched
  pause <- work fetched
  either throwIO (const (pure pause)) turnKept
  where
    work fetched =
      readPolicy cfg >>= \case
        Nothing -> pure 30
        Just policy -> do
          lock <- maybe (get cfg lockPath) pure fetched
          -- Another format may record a held turn elsewhere.
          check (txt lock ["data", "version"] == "1") "Unknown worker lock version"
          active <- held lock
          gauges "idr_kubernetes_pod_replacement_active" [([], maybe 0 (const 1) active)]
          case active of
            Just a ->
              settle cfg lock a >>= \case
                Continue -> pure 2
                Released -> do
                  now <- getCurrentTime
                  modifyIORef' memory (\m -> m {sweepAt = now, verdicts = Map.empty})
                  pure 4
            Nothing -> do
              -- A worker's maintenance postpones evictions only.
              let turn = at lock ["data", "operation"] `notElem` [Null, String ""]
              pending <- requests cfg
              started <- if turn then pure False else serve cfg memory lock policy pending
              if started
                then pure 1
                else do
                  m <- readIORef memory
                  now <- getCurrentTime
                  if now >= m.sweepAt || m.planned /= Just (policy.revision <> T.pack (show policy.phase))
                    then sweep cfg memory turn policy pending
                    else pure 5

reportedAs :: Request -> Text -> Bool
reportedAs r phase = txt r.live ["status", "phase"] == phase

unfinished :: Request -> Bool
unfinished r = txt r.live ["status", "phase"] `notElem` ["Done", "Refused"]

serve :: Server -> IORef Memory -> Value -> Policy -> [Request] -> IO Bool
serve cfg memory lock policy pending = do
  now <- getCurrentTime
  m <- readIORef memory
  let due r = maybe True (<= now) (Map.lookup (meta r.live "uid") m.waiting)
      urgent r = (r.purpose `notElem` [Revocation, Withdrawal], meta r.live "creationTimestamp", meta r.live "name")
  -- One inventory serves the whole pass. The lock was read before it, so
  -- no worker turn can start in between unnoticed.
  shared <- newIORef Nothing
  let world = readIORef shared >>= maybe (observe cfg [] >>= \w -> writeIORef shared (Just w) >> pure w) pure
      go [] = pure False
      go (r : rest) = do
        spent <- (`diffUTCTime` now) <$> getCurrentTime
        if spent > 60 then pure False else step world r >>= \started -> if started then pure True else go rest
  go (sortOn urgent (filter (\r -> unfinished r && due r) pending))
  where
    step world r = do
      result <- trySync (attempt world r)
      case result of
        Right True -> pure True
        Right False -> postpone r >> pure False
        Left e -> do
          logLine ("Replacement of " ++ T.unpack (meta r.live "namespace" <> "/" <> txt r.live ["spec", "pod", "name"]) ++ ": " ++ displayException e)
          postpone r >> pure False
    postpone r = do
      now <- getCurrentTime
      let old = case fromJSON (at r.live ["metadata", "creationTimestamp"]) of
            Success created -> diffUTCTime now created > 300
            _ -> False
      modifyIORef' memory (\m -> m {waiting = Map.insert (meta r.live "uid") (addUTCTime (if old then 60 else 20) now) (Map.filter (> now) m.waiting)})
    reported r = txt r.live ["status", "phase"]
    -- The turn that asked for the successor has ended. Its request serves
    -- until the successor runs, and not at all if the drain did not evict
    -- the Pod.
    attempt _ r | r.purpose == Moved = do
      let ns = meta r.live "namespace"
          name = txt r.live ["spec", "pod", "name"]
          uid = txt r.live ["spec", "pod", "uid"]
      found <- readPod cfg ns name
      waiting <- offered cfg ns name uid
      let stays = case found of
            Just p | meta p "uid" == uid -> at p ["metadata", "deletionTimestamp"] /= Null
            Just p -> not (condition p)
            Nothing -> waiting
      unless stays (discard cfg r)
      pure False
    attempt world r = do
      found <- readPod cfg (meta r.live "namespace") (txt r.live ["spec", "pod", "name"])
      case found of
        Just p
          -- Evicted already. Long terminations do not keep the turn.
          | meta p "uid" == txt r.live ["spec", "pod", "uid"] && at p ["metadata", "deletionTimestamp"] /= Null && reported r `elem` ["Evicting", "Replacing"] -> pure False
          | meta p "uid" == txt r.live ["spec", "pod", "uid"] ->
              -- Our own requests stand for a state of the policy, not for
              -- whoever created the object.
              case (r.purpose, standing policy p) of
                (Rollout, s) | s /= Legacy || policy.phase /= Enforced -> obsolete r
                (Revocation, s) | s /= Withdrawn || policy.phase /= Enforced -> obsolete r
                _ -> do
                  when (r.purpose `elem` [Rollout, Revocation]) (confirmed cfg memory policy)
                  inventory <- world
                  outcome <- try (assess cfg policy inventory r.purpose p >>= begin cfg lock policy r)
                  case outcome of
                    Right started -> do
                      when started (logLine ("Replacing Pod " ++ T.unpack (meta p "namespace" <> "/" <> meta p "name")))
                      pure started
                    Left (halt :: Halt) | ours r -> do
                      -- Let the planner continue with other workloads.
                      now <- getCurrentTime
                      let verdict = (if halt.final then Manual else Retry) (finding p (T.pack (show halt.reason)) halt.message)
                      modifyIORef' memory (\m -> m {verdicts = Map.insert (if r.purpose == Revocation then meta p "uid" else fst (controllerOf p)) (now, verdict) m.verdicts})
                      obsolete r
                    Left halt -> do
                      report cfg r.live (if halt.final then "Refused" else "Blocked") (T.pack (show halt.reason)) halt.message ""
                      pure False
        -- A standalone Pod that its publisher has to create again.
        _ | reported r == "Replacing" -> do
          dropped <- if ours r && null found then withdrawnOffer r else pure False
          case found of
            Just p | condition p && (r.purpose `elem` [Requested, Withdrawal] || isolatedSpec p) -> report cfg r.live "Done" "" "" (meta p "uid")
            _ | dropped -> discard cfg r
            _ -> report cfg r.live "Replacing" "NotReady" "The publisher has not created a Ready Pod yet" ""
          pure False
        -- The turn ended while the Pod was stopping. Its controller tells
        -- whether the successor became Ready.
        _ | reported r == "Evicting" -> report cfg r.live "Done" "NotReady" "Stopped after a long termination" "" >> pure False
        _ -> report cfg r.live "Done" "" "" "" >> pure False
    -- The declaration can drop the Pod meanwhile. Nobody creates it then. A
    -- publisher that has just created it does not offer it at first either.
    withdrawnOffer r = do
      let ns = meta r.live "namespace"
          name = txt r.live ["spec", "pod", "name"]
      awaited <- offered cfg ns name (txt r.live ["spec", "pod", "uid"])
      if awaited then pure False else null <$> readPod cfg ns name
    obsolete r = discard cfg r >> pure False

discard :: Server -> Request -> IO ()
discard cfg r = do
  let path = "/apis/idr.io/v1/namespaces/" <> meta r.live "namespace" <> "/podreplacements/" <> meta r.live "name"
  (code, _) <- api cfg "DELETE" path (object ["apiVersion" .= String "v1", "kind" .= String "DeleteOptions", "preconditions" .= object ["uid" .= meta r.live "uid"]])
  check (code `elem` [200, 202, 404, 409]) ("Cannot remove a finished replacement: HTTP " ++ show code)

-- Servers can restart or join. Renew the proof while it matters.
confirmed :: Server -> IORef Memory -> Policy -> IO ()
confirmed cfg memory policy = do
  now <- getCurrentTime
  m <- readIORef memory
  let valid = case m.verified of
        Just (revision, phase, time, _) -> revision == policy.revision && phase == policy.phase && diffUTCTime now time < 60
        Nothing -> False
  unless valid $ do
    modifyIORef' memory (\x -> x {verified = Nothing})
    servers <- verifyServers cfg policy
    modifyIORef' memory (\x -> x {verified = Just (policy.revision, policy.phase, now, servers)})

ours :: Request -> Bool
ours r = r.purpose `elem` [Rollout, Revocation]

finding :: Value -> Text -> Text -> Finding
finding p = Finding (meta p "namespace") (meta p "name") (snd (controllerOf p))

controllerOf :: Value -> (Text, Text)
controllerOf p = case [o | o <- elements (at p ["metadata", "ownerReferences"]), at o ["controller"] == Bool True] of
  [o] -> (txt o ["uid"], txt o ["kind"] <> "/" <> txt o ["name"])
  _ -> (meta p "uid", "")

elements :: Value -> [Value]
elements (Array xs) = toList xs
elements _ = []

-- Find the next step from the complete state of the cluster.
sweep :: Server -> IORef Memory -> Bool -> Policy -> [Request] -> IO Int
sweep cfg memory turn policy pending = do
  start <- getCurrentTime
  -- A new policy can authorize what an earlier check refused.
  modifyIORef' memory (\m -> if m.planned == Just (policy.revision <> T.pack (show policy.phase)) then m else m {verdicts = Map.empty, stranded = (addUTCTime (-86400) start, [])})
  world <- observe cfg []
  proof <- trySync (confirmed cfg memory policy)
  servers <- maybe 0 (\(_, _, _, n) -> n) . (.verified) <$> readIORef memory
  let judged = [(p, standing policy p) | p <- world.pods]
      legacy = [p | (p, Legacy) <- judged]
      withdrawn = [p | (p, Withdrawn) <- judged]
      publish :: Maybe Text -> Text -> [Finding] -> [Finding] -> [Finding] -> Int -> IO ()
      publish reason message retry manual failed open = do
        let limited = take 50
            status =
              object $
                [ "version" .= (1 :: Int),
                  "revision" .= policy.revision,
                  "phase" .= (case policy.phase of Off -> "off"; Preparing -> "preparing"; Enforced -> "enforced" :: Text),
                  "verified" .= either (const False) (const True) proof,
                  "servers" .= servers,
                  "message" .= either (T.pack . displayException) (const message) proof,
                  -- Replacements that the rollout still owes.
                  "outstanding" .= open,
                  "withdrawn" .= length withdrawn,
                  "exempt" .= length [() | (_, Exempt) <- judged],
                  "blocked" .= limited retry,
                  "manual" .= limited manual,
                  "failed" .= limited failed
                ]
                  -- A machine-readable reason, which bootstrap's wait reads.
                  ++ ["reason" .= r | Just r <- [reason]]
            raw = T.decodeUtf8 (bytes status)
        let reasons fs = [([("reason", r)], n) | (r, n) <- Map.toList (Map.fromListWith (+) [(f.reason, 1) | f <- fs])]
            total = fromIntegral . length
        gauges "idr_kubernetes_isolation_verified" [([], either (const 0) (const 1) proof)]
        gauges "idr_kubernetes_isolation_phase" [([("phase", T.toLower (T.pack (show policy.phase)))], 1)]
        gauges "idr_kubernetes_isolation_pods" [([("state", s)], n) | (s, n) <- [("outstanding", fromIntegral open), ("withdrawn", total withdrawn), ("exempt", total [() | (_, Exempt) <- judged]), ("manual", total manual), ("failed", total failed)]]
        gauges "idr_kubernetes_isolation_blocked" (reasons retry)
        current <- get cfg statusPath
        when (txt current ["data", "status"] /= raw) $ do
          (code, _) <- patch cfg statusPath current [] ["data" .= object ["status" .= raw]]
          check (code `elem` [200, 409]) ("Cannot publish the rollout status: HTTP " ++ show code)
          unless (T.null message) (logLine (T.unpack message))
      next :: Int -> IO Int
      next seconds = do
        end <- getCurrentTime
        observeSeconds "idr_kubernetes_rollout_sweep" [("phase", T.toLower (T.pack (show policy.phase)))] (realToFrac (diffUTCTime end start))
        gauges "idr_kubernetes_rollout_last_sweep_seconds" [([], realToFrac (diffUTCTime end start))]
        -- A large cluster must not be scanned without a pause.
        let pause = max (fromIntegral seconds) (min 120 (4 * diffUTCTime end start))
        modifyIORef' memory (\m -> m {sweepAt = addUTCTime pause end, planned = Just (policy.revision <> T.pack (show policy.phase))})
        pure (min seconds 5)
      healthy = either (const False) (const True) proof
  case policy.phase of
    Off -> do
      mapM_ (discard cfg) (filter ours pending)
      publish Nothing "" [] [] [] 0
      next (if healthy then 600 else 10)
    Preparing -> do
      let ready = sufficient world legacy
      publish (either (const (Just "AwaitingWorkers")) (const Nothing) ready) (either ("Preparing Pod isolation. " <>) (const "Enough workers support Pod isolation") ready) [] [] [] (length legacy)
      if healthy && ready == Right ()
        then do
          (code, _) <- patch cfg policyPath policy.live [] ["data" .= object ["phase" .= String "enforced"]]
          check (code `elem` [200, 409]) ("Cannot start enforcement: HTTP " ++ show code)
          when (code == 200) (logLine "Enforcing Pod isolation for new Pods")
          next 0
        else next 30
    Enforced | not healthy -> do
      publish Nothing "" [] [] [] (length legacy)
      next 10
    Enforced -> do
      failed <- concat <$> mapM unresolved (filter (\r -> ours r && not (unfinished r)) pending)
      mapM_ (discard cfg) [r | r <- pending, ours r, txt r.live ["status", "phase"] `elem` ["Blocked", "Refused"]]
      known <- (.verdicts) <$> readIORef memory
      let groups = Map.toList (Map.fromListWith (flip (<>)) [(fst (controllerOf p), [p]) | p <- legacy])
          recent (key, _) = case Map.lookup key known of
            Just (time, Manual _) -> diffUTCTime start time < 600
            Just (time, _) -> diffUTCTime start time < 60
            Nothing -> False
          (checked, due) = partition ((turn ||) . recent) groups
          (postponed, revoked) = partition ((turn ||) . recent) [(meta p "uid", [p]) | p <- withdrawn]
          kept = [(key, v) | (key, _) <- postponed ++ checked, Just v <- [Map.lookup key known]]
      (begun, found) <- search world [(key, ps, Revocation) | (key, ps) <- revoked] []
      (moved, results) <- if begun then pure (False, found) else search world [(key, ps, Rollout) | (key, ps) <- due] found
      modifyIORef' memory (\m -> m {verdicts = Map.fromList ([(key, (start, v)) | (key, v) <- results] ++ kept)})
      (jobsAt, jobsKnown) <- (.stranded) <$> readIORef memory
      jobs <- if diffUTCTime start jobsAt < 300 then pure jobsKnown else incompatibleJobs
      unless (diffUTCTime start jobsAt < 300) (modifyIORef' memory (\m -> m {stranded = (start, jobs)}))
      let verdictsNow = results ++ [(key, v) | (key, (_, v)) <- kept]
          retry = [f | (_, Retry f) <- verdictsNow]
          manual = [f | (_, Manual f) <- verdictsNow]
          settledKeys = [key | (key, Manual _) <- verdictsNow]
          -- Outside the turn, only a publisher can still finish these.
          awaited = [Finding (meta r.live "namespace") (txt r.live ["spec", "pod", "name"]) "" "NotReady" (txt r.live ["status", "message"]) | r <- pending, ours r, reportedAs r "Replacing"]
          open = sum [length ps | (key, ps) <- groups, key `notElem` settledKeys]
      publish Nothing (if null legacy && null withdrawn then "" else T.pack (show open ++ " Pods wait for isolation, " ++ show (length withdrawn) ++ " lost their exception")) retry (manual ++ jobs) (failed ++ awaited) open
      _ <- next (if begun || moved then 0 else if null legacy && null withdrawn && null failed && null awaited then 600 else if null retry && null failed && null awaited && null due then 180 else 30)
      pure (if begun || moved then 0 else 5)
  where
    -- Stop at the first Pod that can move. Its request passes all checks
    -- once more before the eviction.
    search _ [] results = pure (False, results)
    search world ((key, ps, purpose) : rest) results = do
      let p = head' ps
      outcome <- trySync (try (assess cfg policy world purpose p))
      case outcome of
        Right (Right a)
          | a.surges && purpose == Rollout,
            Just path <- a.location -> do
              rolled <- try (restart cfg policy path)
              search world rest ((key, Retry (either (\(halt :: Halt) -> finding p (T.pack (show halt.reason)) halt.message) (const (finding p "NotReady" "The DaemonSet's own rollout replaces its Pods")) rolled)) : results)
        Right (Right a) -> do
          created <- create p purpose (maybe "" id a.location)
          case created of
            Nothing -> pure (True, results)
            Just f -> search world rest ((key, Retry f) : results)
        Right (Left (halt :: Halt)) -> search world rest ((key, (if halt.final then Manual else Retry) (finding p (T.pack (show halt.reason)) halt.message)) : results)
        Left e -> search world rest ((key, Retry (finding p "Unknown" (T.pack (displayException e)))) : results)
    head' = \case
      x : _ -> x
      [] -> Null
    create p purpose location = do
      let body =
            object
              [ "apiVersion" .= String "idr.io/v1",
                "kind" .= String "PodReplacement",
                "metadata" .= object ["name" .= ("isolation-" <> meta p "uid"), "namespace" .= meta p "namespace"],
                "spec" .= object ["pod" .= object ["name" .= meta p "name", "uid" .= meta p "uid"], "requester" .= String "isolation", "generation" .= T.take 256 location, "mode" .= if purpose == Revocation then "Evict" else "Replace" :: Text]
              ]
      (code, reply) <- api cfg "POST" ("/apis/idr.io/v1/namespaces/" <> meta p "namespace" <> "/podreplacements") body
      if
        | code `elem` [201, 409] -> pure Nothing
        | code `elem` [403, 422] -> pure (Just (finding p "Unauthorized" (txt reply ["message"])))
        | otherwise -> fail ("Cannot request a Pod replacement: HTTP " ++ show code)
    -- A replacement that did not become Ready stays listed until its
    -- controller recovers or is gone.
    unresolved r = case (txt r.live ["status", "reason"], txt r.live ["spec", "generation"]) of
      (why, path) | why /= "" && path /= "" -> do
        (code, v) <- api cfg "GET" path Null
        let number ks = case at v ks of Number n -> n; _ -> 0
            settled =
              code == 404
                || at v ["spec", "replicas"] == Number 0
                || (txt v ["kind"] == "DaemonSet" && number ["status", "numberReady"] == number ["status", "desiredNumberScheduled"])
                || (txt v ["kind"] /= "DaemonSet" && number ["status", "readyReplicas"] == number ["spec", "replicas"])
        if settled
          then discard cfg r >> pure []
          else pure [Finding (meta r.live "namespace") (txt r.live ["spec", "pod", "name"]) (txt v ["kind"] <> "/" <> meta v "name") why (txt r.live ["status", "message"])]
      _ -> discard cfg r >> pure []
    -- These create no Pod that the sweep could see.
    incompatibleJobs = do
      jobs <- get cfg "/apis/batch/v1/jobs" >>= items "JobList"
      crons <- get cfg "/apis/batch/v1/cronjobs" >>= items "CronJobList"
      let finished j = or [txt c ["status"] == "True" && txt c ["type"] `elem` ["Complete", "Failed"] | c <- elements (at j ["status", "conditions"])]
          asPod v path = object ["metadata" .= object ["namespace" .= meta v "namespace"], "spec" .= at v path]
          devices spec = any (\c -> at c ["volumeDevices"] `notElem` [Null, toJSON ([] :: [Value])]) (concatMap (elements . field spec) ["containers", "initContainers"])
          incompatible v path = devices (at v path) || any (\k -> at v (path ++ [k]) == Bool True) ["hostUsers", "hostNetwork", "hostPID", "hostIPC"]
          stranding kind' path message vs = [Finding (meta v "namespace") "" (kind' <> "/" <> meta v "name") (kind' <> "Template") message | v <- vs, not (exempt policy (asPod v path)), incompatible v path]
      pure $
        stranding "Job" ["spec", "template", "spec"] "Admission rejects the Pods of this Job. Declare a corrected Job. IDR replaces it only if it provably never started." (filter (not . finished) jobs)
          ++ stranding "CronJob" ["spec", "jobTemplate", "spec", "template", "spec"] "Admission rejects the Jobs of this CronJob. Correct its template." crons

-- Every Pod that shares its worker's users needs a place on the workers
-- that isolate, all of them together. Jobs finish where they are.
sufficient :: World -> [Value] -> Either Text ()
sufficient world legacy
  | null eligible = Left "No open worker supports Pod user namespaces yet"
  | otherwise = accommodate world {nodes = eligible} (mapMaybe successor legacy)
  where
    label = Key.fromText (capabilityLabel userNamespaces)
    eligible = [n | n <- world.nodes, at n ["metadata", "labels", label] == String "v1"]
    kinds p = [txt o ["kind"] | o <- elements (at p ["metadata", "ownerReferences"])]
    successor p
      -- A Pod that nobody could place yet loses nothing.
      | launcher p || "Job" `elem` kinds p || scheduled p == "" = Nothing
      | "DaemonSet" `elem` kinds p && scheduled p `notElem` map (`meta` "name") world.nodes = Nothing
      | Object o <- p, Object spec <- at p ["spec"] = Just (Object (K.insert "spec" (Object (K.insert "nodeSelector" (Object (K.insert label "v1" (selectorOf spec))) spec)) o))
      | otherwise = Nothing
    selectorOf spec = case K.lookup "nodeSelector" spec of
      Just (Object labels) -> labels
      _ -> K.empty
