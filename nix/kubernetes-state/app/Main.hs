{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import API
import Bootstrap
import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, catch, finally, fromException, throwIO)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Crypto.Random (getRandomBytes)
import Data.Aeson
import Data.ByteString qualified as B
import Data.IORef
import Data.List (groupBy, partition, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601ParseM)
import GHC.Clock (getMonotonicTime)
import History
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (limitDescriptors)
import MAlonzo.Code.Foreign qualified as Kernel
import Plan
import Pods
import Report
import Secrets
import System.Directory (XdgDirectory (XdgState), createDirectoryIfMissing, getXdgDirectory)
import System.Environment (getArgs, getEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FileLock (SharedExclusive (Exclusive), withTryFileLock)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- The units of the service by their flag, and what started each.
triggers :: [(String, Text)]
triggers = [("--service", "start"), ("--reload", "reload"), ("--pass", "deployment"), ("--pods", "pods"), ("--retry", "retry")]

main :: IO ()
main = do
  start <- getMonotonicTime
  limitDescriptors
  getArgs >>= \case
    ["validate", source, target] -> validate source target
    ["export", file, target] -> exportManifests file target
    ["bootstrap", file, settings, target] -> bootstrap file settings target
    "run" : file : url : serverName : ca : refs : mode : seconds : args -> do
      plan <- load file
      paths <- either fail pure =<< eitherDecodeFileStrict' refs
      trigger <- case args of
        [] -> pure Nothing
        [flag] | Just t <- lookup flag triggers -> pure (Just t)
        _ -> fail "Unexpected Kubernetes state argument"
      root <- case trigger of
        Nothing -> do
          directory <- getXdgDirectory XdgState ("idr-kubernetes-state" </> T.unpack (owner plan))
          createDirectoryIfMissing True directory
          pure directory
        Just _ -> getEnv "STATE_DIRECTORY"
      seconds' <- maybe (fail "Invalid timeout") pure (readMaybe seconds)
      digest <- T.pack . show . hashWith SHA256 <$> B.readFile file
      answered <- newIORef True
      missing <- newIORef Nothing
      -- A pass follows the deployment's run within seconds and must not
      -- replace what that run reports.
      let repair = args == ["--pass"]
      report <- newReport (root </> (if repair then "pass.prom" else "metrics.prom") <$ trigger) (fromMaybe "command" trigger)
      let client = apiClient (T.pack url) (T.pack serverName) ca paths answered missing report
          bounded action = writeIORef missing Nothing >> timeout (seconds' * 1000000) action >>= maybe expired pure
          expired = do
            reason <- readIORef missing
            reached <- readIORef answered
            throwIO (case reason of Just r | reached -> Unprepared r; _ -> TimedOut)
          -- The service's runs wait for each other. The command does not.
          exclusive patient action = attempt patient (seconds' :: Int)
            where
              attempt waiting remaining =
                withTryFileLock (root </> "apply.lock") Exclusive (const action) >>= \case
                  Just result -> pure result
                  Nothing | waiting && remaining > 0 -> do
                    when (remaining == seconds') (logLine "Waiting for another Kubernetes application")
                    threadDelay 1000000
                    attempt waiting (remaining - 1)
                  Nothing -> throwIO Busy
      case args of
        ["--pods"] -> do
          api <- client
          scales <- newIORef Map.empty
          keepPods api digest plan (matchesLive api (owner plan)) $ \scope desired -> exclusive False . bounded $ do
            loaded <- snapshot paths plan {scopes = [scope {resources = [desired]}]}
            sequence_ [applyObject api (owner plan) ApplyOnly scales s v | s <- scopes loaded, v <- resources s]
        ["--retry"] -> do
          api <- client
          trySync (bounded (announceDeployment api digest plan)) >>= \case
            Right () -> pure ()
            Left failure -> do
              logLine (describe failure)
              reached <- readIORef answered
              exitWith (ExitFailure (snd (ending reached failure)))
        _ -> do
          let done = finish report start (sum (map (length . resources) (scopes plan)))
              intent
                | repair = Repair
                | args == ["--service"] = IfChanged
                | otherwise = Always
          started <- getMonotonicTime
          result <- trySync . exclusive (isJust trigger) $ do
            since report "lock" started
            api <- client
            loaded <- snapshot paths plan
            held <- heldValues paths
            scales <- newIORef Map.empty
            let apply phase desired = reconcile api scales desired phase
                wait = mode == "wait"
                actual ids
                  | wait && not repair = Wait ids
                  | otherwise = ApplyOnly
                -- The attempt decides whether the run is repeated, not its rollback.
                rollback old = do
                  attempt <- readIORef answered
                  timed report "rollback" (bounded (apply Restore old)) `finally` writeIORef answered attempt
                -- The tally leaves out scales to zero, which drains record in scales.
                wrote = (\objects drains -> not (Map.null objects && Map.null drains)) <$> readIORef (tally report) <*> readIORef scales
            publish root intent (url, serverName) wait plan loaded held (timed report "checks" . bounded . snapshotPrevious api loaded) (\ids -> Map.map uid <$> timed report "apply" (bounded (apply (actual ids) loaded))) wrote rollback
          case result of
            Right outcome -> done outcome
            Left failure -> do
              when (fromException failure == Just Busy) (since report "lock" started)
              reached <- readIORef answered
              let (outcome, code) = ending reached failure
              logLine (describe failure)
              done outcome
              exitWith (ExitFailure code)
    _ -> fail "Expected validate, export or run"

-- The outcome of a run that failed, and its exit status. A run reads every
-- object again before it writes, so repeating one is safe, also after a
-- write whose result is unknown. Units count 77 as success, so that a
-- deployment does not depend on the order of the publisher, bootstrap and
-- the workers.
ending :: Bool -> SomeException -> (Text, Int)
ending reached failure = case fromException failure of
  Just (Unprepared _) -> ("waiting", 77)
  Just (Importing _) -> ("waiting", 77)
  Just Busy -> ("unavailable", 75)
  _ | not reached -> ("unavailable", 75)
  _ -> ("failed", 1)

-- Rollback restores declared objects. It never compensates by withdrawing
-- a new object or replaying a prior retirement.
data Phase = ApplyOnly | Wait UIDs | Restore

-- The precondition distinguishes a late, still possible scale write from
-- one that either committed or can no longer commit.
data DrainScale = DrainScale Text Value

type Scales = IORef (Map.Map Text DrainScale)

reconcile :: API -> Scales -> Plan -> Phase -> IO Objects
reconcile api scales plan phase = do
  let expected = owner plan
  writeIORef (discovery api) Map.empty
  -- Delegation is a separate privileged operation. Check all scopes
  -- before starting the first wave, including empty cleanup-only ones.
  mapM_ (verifyScope api expected) (scopes plan)
  -- A rollback restores what it can instead.
  case phase of
    Restore -> pure ()
    _ -> requireBootstrap api plan
  stamped <- rollOnSecrets api plan
  lost <- newIORef False
  -- A workload that rolls out for a changed Secret finds the new data.
  let order (_, v) =
        ( wave v,
          case kind v of
            "Namespace" -> 0 :: Int
            "CustomResourceDefinition" -> 1
            "Secret" | apiVersion v == "v1" -> 2
            _ -> 3
        )
      entries = [(scope, v) | scope <- scopes stamped, v <- resources scope]
      attempt entry@(scope, desired) = do
        let applied = Just . (,) entry <$> applyObject api expected phase scales scope desired
            what = T.unpack (kind desired <> " " <> name desired) ++ ". "
        case phase of
          -- Bootstrap may already have withdrawn the rights for an object
          -- that the declaration drops. The rollback goes on with the others.
          Restore ->
            applied `catch` \case
              Unprepared reason -> do
                changedByRun <- touched api scales scope desired
                if changedByRun
                  then logLine ("Cannot restore " ++ what ++ reason) >> writeIORef lost True
                  else logLine ("Not restoring " ++ what ++ "The run has neither drained nor removed it. " ++ reason)
                pure Nothing
              other -> throwIO other
          _ -> applied
  appliedObjects <- forM (groupBy (\a b -> order a == order b) (sortOn order entries)) $ \batch -> do
    applied <- catMaybes <$> mapM attempt batch
    timed (runReport api) "readiness" $
      await
        api
        (case phase of Wait _ -> True; _ -> False)
        [(live, applyObject api expected phase scales scope (modifyMetadata (put "uid" (String (uid live))) desired)) | ((scope, desired), live) <- applied]
    pure [(objectID (namespace scope) requested, live) | ((scope, requested), live) <- applied]
  case phase of
    Restore -> readIORef lost >>= \failed -> when failed (fail "RBAC refuses to restore objects that the run changed")
    ApplyOnly -> timed (runReport api) "cleanup" (cleanup api plan Map.empty scales)
    Wait ids -> timed (runReport api) "cleanup" (cleanup api plan ids scales)
  pure (Map.fromList (concat appliedObjects))

-- Before the first write, what has to be there for the declaration: the
-- publisher's rights and the kinds of the first wave. A run that waits for
-- it changes nothing. A kind of a later wave may come
-- from an earlier one, such as an operator that defines its own.
requireBootstrap :: API -> Plan -> IO ()
requireBootstrap api plan = forM_ (scopes plan) $ \scope -> do
  let ns = namespace scope
      -- A retirement names its object at the top level and comes last.
      -- RBAC cannot grant the creation of an object by its name.
      targets = [(v, [(["create"], []), (["get", "patch"], [name v])], wave v > first) | v <- resources scope] ++ [(r, [(["get", "delete"], [txt r ["name"]])], True) | r <- retire scope]
  custom <- forM targets $ \(v, needs, later) -> do
    let group = fst (T.breakOnEnd "/" (apiVersion v))
    plural <- case Map.lookup (group, kind v) defined of
      Just known -> pure (Just known)
      Nothing
        | later -> untilReady (discover api ns (apiVersion v) (kind v))
        | otherwise -> Just <$> collection api ns (apiVersion v) (kind v)
    pure [rule (T.dropEnd 1 group) [T.takeWhileEnd (/= '/') p] verbs names | Just p <- [plural], not (derived v), (verbs, names) <- needs]
  let needed = (if T.null ns then [] else rights scope) ++ concat custom
  unless (null needed) (requireRights api ns needed)
  where
    first = case [w | s <- scopes plan, d <- resources s, Just w <- [wave d]] of
      [] -> Nothing
      waves -> Just (minimum waves)
    defined =
      Map.fromList
        [ ((txt d ["spec", "group"] <> "/", txt d ["spec", "names", "kind"]), txt d ["spec", "names", "plural"])
        | s <- scopes plan,
          d <- resources s,
          apiVersion d == "apiextensions.k8s.io/v1" && kind d == "CustomResourceDefinition"
        ]

-- A slow rollout should only reread its own status. Replaying the whole
-- declaration on each check would also call unrelated admission webhooks.
-- The objects are observed together: a finished Job may expire while another
-- one is not ready. Each comes with the action that applies it again.
await :: API -> Bool -> [(Value, IO Value)] -> IO ()
await api wait applied = observe (1 :: Int) [(reapply, "", live) | (live, reapply) <- applied]
  where
    observe polls objects = do
      left <- catMaybes <$> mapM (check polls) objects
      unless (null left) $ do
        threadDelay 1000000
        mapM refresh left >>= observe (polls + 1)
    check polls (reapply, lastMessage, current) =
      (Nothing <$ ready wait current) `catch` \(Pending message) -> do
        when (lastMessage /= message) (logLine message)
        -- About as often as kubelet tries again to start a Pod.
        when (polls `mod` 10 == 0) (unimported api current)
        pure (Just (reapply, message, current))
    refresh (reapply, message, current) = do
      root <- collection api (txt current ["metadata", "namespace"]) (apiVersion current) (kind current)
      next <- get api (root <> "/" <> name current)
      unless (uid next == uid current) (fail ("Replaced while waiting for " ++ T.unpack (name current)))
      (reapply,message,) <$> if field (metadata next) "generation" == field (metadata current) "generation" then pure next else reapply

-- Stops the run when a rollout waits for nothing but images that the
-- workers of its Pods have not imported, as when the workers are deployed
-- after the publisher. The rollout goes on, and the repetition of the run
-- waits for it. A list that fails proves nothing.
unimported :: API -> Value -> IO ()
unimported api v = do
  let ns = txt v ["metadata", "namespace"]
      owned = case (apiVersion v, kind v) of
        ("v1", "Pod") -> pure [v]
        ("apps/v1", "Deployment") -> controlled api ns "apps/v1" "ReplicaSet" [v] >>= controlled api ns "v1" "Pod"
        parent | parent `elem` [("apps/v1", "DaemonSet"), ("apps/v1", "StatefulSet"), ("batch/v1", "Job")] -> controlled api ns "v1" "Pod" [v]
        _ -> pure []
      started p = terminating p || txt p ["status", "phase"] `elem` ["Succeeded", "Failed"] || any (\c -> txt c ["type"] == "Ready" && txt c ["status"] == "True") (items (at p ["status", "conditions"]))
      missing p = any (\c -> txt c ["state", "waiting", "reason"] == "ErrImageNeverPull") (concatMap (items . (\k -> at p ["status", k])) ["initContainerStatuses", "containerStatuses"])
  found <- trySync owned
  case filter (not . started) <$> found of
    Right waiting@(_ : _) | all missing waiting -> throwIO (Importing (T.unpack (kind v <> "/" <> name v)))
    _ -> pure ()

ready :: Bool -> Value -> IO ()
ready wait v = do
  let needed = case (apiVersion v, kind v) of
        ("apiextensions.k8s.io/v1", "CustomResourceDefinition") -> ["NamesAccepted", "Established"]
        _ -> [a | let a = annotation v "idr.io/wait", a /= ""]
      generation = field (metadata v) "generation"
      fresh observed = observed == Null || observed == generation
      matches cond c = txt c ["type"] == cond && txt c ["status"] == "True" && fresh (field c "observedGeneration")
  forM_ needed $ \cond ->
    unless
      (fresh (at v ["status", "observedGeneration"]) && any (matches cond) (items (at v ["status", "conditions"])))
      (retry ("Waiting for " ++ T.unpack (kind v <> "/" <> name v <> " " <> cond)))
  let count k = case at v ["status", k] of Null -> Number 0; n -> n
      replicas = case at v ["spec", "replicas"] of Null -> Number 1; n -> n
      observed = at v ["status", "observedGeneration"] == generation
      rolled = observed && all ((== replicas) . count) ["updatedReplicas", "readyReplicas", "replicas"]
      -- Kubernetes replaces these Pods only once somebody deletes them.
      manual = txt v ["spec", "updateStrategy", "type"] == "OnDelete"
      stateful =
        observed
          && count "readyReplicas" == replicas
          && count "availableReplicas" == replicas
          && count "replicas" == replicas
          && case (replicas, count "updatedReplicas", at v ["spec", "updateStrategy", "rollingUpdate", "partition"]) of
            _ | manual -> True
            (Number desired, Number updated, Number boundary) -> updated >= desired - boundary
            _ -> count "updatedReplicas" == replicas
      healthy = case (apiVersion v, kind v) of
        ("apps/v1", "Deployment") -> rolled && count "availableReplicas" == replicas
        ("apps/v1", "StatefulSet") -> stateful
        ("apps/v1", "DaemonSet") -> observed && all ((== count "desiredNumberScheduled") . count) ("numberAvailable" : ["updatedNumberScheduled" | not manual])
        ("v1", "Pod") -> any (matches "Ready") (items (at v ["status", "conditions"]))
        ("batch/v1", "Job") -> any (matches "Complete") (items (at v ["status", "conditions"]))
        _ -> True
  when (wait && not healthy) (retry ("Waiting for readiness of " ++ T.unpack (kind v <> "/" <> name v)))

independent :: Value -> Bool
independent v = field (metadata v) "ownerReferences" `elem` [Null, toJSON ([] :: [Value])] && annotation v "kubernetes.io/config.mirror" == ""

applyObject :: API -> Text -> Phase -> Scales -> Scope -> Value -> IO Value
applyObject api expected phase scales scope desired = do
  let ns = namespace scope
  root <- collection api ns (apiVersion desired) (kind desired)
  let path = root <> "/" <> name desired
  -- A recovered leaf can expire between preflight and the readiness deadline.
  valid <-
    if not (T.null (uid desired)) && kind desired == "Secret" && txt desired ["type"] == "kubernetes.io/tls"
      then pairedTLS (name desired) (obj (field desired "data"))
      else pure True
  case phase of
    -- The current certificate stays, rather than one that no client accepts.
    Restore | not valid -> do
      logLine ("Keeping " ++ T.unpack path ++ ", whose previous certificate has expired")
      get api path
    _ -> do
      unless valid (fail ("Expired TLS certificate for " ++ T.unpack path))
      applyAt api expected phase scales ns root desired

applyAt :: API -> Text -> Phase -> Scales -> Text -> Text -> Value -> IO Value
applyAt api expected phase scales ns root desired = do
  let manager = expected
      path = root <> "/" <> name desired
      query = "?fieldValidation=Strict&fieldManager=" <> manager
      managed = annotate "idr.io/state" expected desired
      pin = case phase of
        Wait ids -> Map.lookup (objectID ns desired) ids
        _ -> Nothing
  initial <- untilReady $ do
    existing <- lookupObject api path
    let check ident =
          unless
            ((uid <$> existing) == Just ident)
            (fail ("Object identity changed at " ++ T.unpack path))
    forM_ pin check
    unless (T.null (uid desired)) (check (uid desired))
    case existing of
      Nothing -> do
        let body = managed
        _ <- request api Create (root <> query <> "&dryRun=All") body >>= success path
        created <- writeObject api Create (root <> query) body
        created <$ changed api "created" path
      Just v -> pure v
  -- Once created, never issue another POST for this object in this pass.
  retryFrom initial (get api path) $ \current -> do
    unless (uid current == uid initial) (fail ("Object replaced at " ++ T.unpack path))
    case phase of
      Restore -> do
        saved <- readIORef scales
        forM_ (Map.lookup (uid current) saved) $ \(DrainScale before _) ->
          when (rv current == before) (retry ("Unconfirmed scale change at " ++ T.unpack path))
      _ -> pure ()
    unless
      (independent current && annotation current "idr.io/state" == expected && field (metadata current) "deletionTimestamp" == Null)
      (fail ("Refusing to claim or replace " ++ T.unpack path ++ ", which does not carry the annotation idr.io/state=" ++ T.unpack expected ++ ", has an owner or is being deleted"))
    live <- transfer api path manager current
    when (T.null (uid live) || T.null (rv live)) (fail "Missing apply precondition")
    let payload = atVersion live managed
        url = path <> query <> "&force=true"
    result <- request api Apply (url <> "&dryRun=All") payload
    applied <- case (result, phase) of
      ((422, _), Restore) -> success path result
      ((422, _), _) | apiVersion desired == "batch/v1" && kind desired == "Job" -> correctJob api root query managed live
      _ -> do
        preview <- success path result
        if preview == live
          then pure live
          else do
            updated <- writeObject api Apply url payload
            updated <$ changed api "changed" path
    case phase of
      Restore | at desired ["spec", "replicas"] == Null && at applied ["spec", "replicas"] == Number 0 -> do
        -- A manually zeroed HPA target stays disabled. Restore only the
        -- same UID we drained, through scale, without claiming replicas.
        saved <- readIORef scales
        forM_ (Map.lookup (uid applied) saved) $ \(DrainScale _ previous) -> scale api scales path applied previous
      _ -> pure ()
    pure applied

-- The template of a Job is immutable. Replace a Job that admission keeps
-- from ever creating a Pod, provided that it never ran one. Keep its name
-- and declared suspension.
correctJob :: API -> Text -> Text -> Value -> Value -> IO Value
correctJob api root query desired original = do
  let path = root <> "/" <> name original
      refuse why = fail ("Cannot change the template of Job " ++ T.unpack path ++ ". " ++ why)
      pods = T.replace "/apis/batch/v1/" "/api/v1/" (T.dropWhileEnd (/= '/') root) <> "pods"
      trial v = do
        let candidate = modifyMetadata (dropField "name" . put "generateName" (String "idr-preview-")) v
        request api Create (root <> query <> "&dryRun=All") candidate
      stripped v =
        object
          [ "apiVersion" .= String "batch/v1",
            "kind" .= String "Job",
            "metadata" .= object ["namespace" .= field (metadata v) "namespace"],
            "spec" .= dropField "selector" (modifyTemplate (field v "spec"))
          ]
      modifyTemplate spec = put "template" (put "metadata" (object []) (field spec "template")) spec
      proven v = do
        inventory <- listObjects api pods
        let status = field v "status"
            mine p = any (\ref -> txt ref ["uid"] == uid v) (items (field (metadata p) "ownerReferences")) || txt p ["metadata", "labels", "batch.kubernetes.io/controller-uid"] == uid v
            zero k = field status k `elem` [Null, Number 0, object [], toJSON ([] :: [Value])]
            untouched =
              field status "startTime" == Null
                && field status "completionTime" == Null
                && all zero ["active", "ready", "succeeded", "failed", "terminating"]
                && all zero ["uncountedTerminatedPods", "completedIndexes", "failedIndexes"]
                && all ((== "Suspended") . (`txt` ["type"])) (items (field status "conditions"))
            standard =
              at v ["spec", "managedBy"] `elem` [Null, String "kubernetes.io/job-controller"]
                && at v ["spec", "manualSelector"] `elem` [Null, Bool False]
                && independent v
        pure (Kernel.recreate (field (metadata v) "generation" == Number 1) (at v ["spec", "suspend"] == Bool True) standard untouched (not (any mine inventory)))
      isolation reply = "IDR Pod isolation" `T.isInfixOf` txt reply ["message"]
  (_, rejection) <- trial (stripped original)
  unless (isolation rejection) (refuse "Declare a new name.")
  safe <- proven original
  unless safe (refuse "Admission rejects its Pods, but a task may already have started. IDR never repeats a Job. Declare a new name once you have checked its work.")
  -- The correction must be acceptable before the original goes.
  accepted <- trial desired
  unless (fst accepted == 201) (refuse ("Admission also rejects the correction with HTTP " ++ show (fst accepted)))
  latest <- get api path
  still <- proven latest
  unless (still && uid latest == uid original && rv latest == rv original) (retry ("Job changed during its correction at " ++ T.unpack path))
  logLine ("Replacing Job " ++ T.unpack path ++ ", which never started")
  remove api root latest
  -- The name is free now. Report the gap until the same declaration fills it.
  untilReady $ do
    existing <- lookupObject api path
    case existing of
      Just v
        | annotation v "idr.io/state" == annotation desired "idr.io/state" && independent v -> pure v
        | otherwise -> fail ("Another writer created " ++ T.unpack path)
      Nothing -> do
        result@(status, _) <- request api Create (root <> query) desired
        if status == 201
          then success path result
          else retry ("Job is missing at " ++ T.unpack path ++ ", creation failed with HTTP " ++ show status)

matchesLive :: API -> Text -> Scope -> Value -> Value -> IO Bool
matchesLive api expected scope desired live = do
  root <- collection api (namespace scope) (apiVersion desired) (kind desired)
  -- Credentials inside a Pod would have to be read for this comparison.
  if marker desired
    then pure False
    else do
      let payload = atVersion live (annotate "idr.io/state" expected desired)
      (status, preview) <- request api Apply (root <> "/" <> name desired <> "?fieldManager=" <> expected <> "&force=true&dryRun=All") payload
      pure (status == 200 && field preview "spec" == field live "spec" && field (metadata preview) "labels" == field (metadata live) "labels")

-- A controller that paused an operation may take a new token as the
-- operator's wish to try again. It carries no authority.
announceDeployment :: API -> Text -> Plan -> IO ()
announceDeployment api digest plan = forM_ [s | s <- scopes plan, retryToken s == Just True] $ \scope -> do
  verifyScope api (owner plan) scope
  token <- getRandomBytes 16
  let root = "/api/v1/namespaces/" <> namespace scope <> "/configmaps"
      body =
        object
          [ "apiVersion" .= String "v1",
            "kind" .= String "ConfigMap",
            "metadata" .= object ["name" .= deploymentToken, "namespace" .= namespace scope],
            "data" .= object ["declaration" .= digest, "token" .= T.concat (map (T.pack . printf "%02x") (B.unpack token))]
          ]
  untilReady $ do
    existing <- lookupObject api (root <> "/" <> deploymentToken)
    case existing of
      Nothing -> void (writeObject api Create root body)
      Just _ -> void (writeObject api Apply (root <> "/" <> deploymentToken <> "?fieldManager=idr-deployment&force=true") body)

deploymentToken :: Text
deploymentToken = "idr-deployment"

-- POST is create-only, whereas an unconditioned Apply could overwrite a
-- competing creator. Upgrade only our own initial Update entry, before the
-- first Apply (client-go/util/csaupgrade), so omissions relinquish fields.
transfer :: API -> Text -> Text -> Value -> IO Value
transfer api path manager live = do
  let entries = zip [0 :: Int ..] (items (field (metadata live) "managedFields"))
      mine = [(i, txt entry ["operation"]) | (i, entry) <- entries, txt entry ["manager"] == manager, txt entry ["subresource"] == ""]
  case mine of
    [(index, "Update")] -> do
      let patch op p x = object ["op" .= String op, "path" .= String p, "value" .= String x]
          body = toJSON [patch "test" "/metadata/uid" (uid live), patch "test" "/metadata/resourceVersion" (rv live), patch "replace" ("/metadata/managedFields/" <> T.pack (show index) <> "/operation") "Apply"]
      writeObject api Patch path body
    _ -> pure live

removable :: Value -> Bool
removable v =
  Kernel.removable finalized loadBalancer (ephemeral v)
    && not (T.isPrefixOf "system:" (name v))
    && (kind v /= "ConfigMap" || name v `notElem` ["kube-root-ca.crt", deploymentToken])
    && (kind v /= "ServiceAccount" || name v /= "default")
    && (kind v /= "Secret" || txt v ["type"] /= "kubernetes.io/service-account-token")
    && not (kind v == "Service" && txt v ["metadata", "namespace"] == "default" && name v == "kubernetes")
  where
    finalizers = items (field (metadata v) "finalizers")
    finalized = not (null finalizers || (terminating v && String "orphan" `elem` finalizers))
    loadBalancer = kind v == "Service" && txt v ["spec", "type"] == "LoadBalancer"

terminating :: Value -> Bool
terminating v = field (metadata v) "deletionTimestamp" /= Null

-- Whether the run has changed an object that RBAC no longer lets it
-- restore. A run changes an object that the declaration drops only when it
-- drains or removes it. An object that cannot be read counts as changed.
touched :: API -> Scales -> Scope -> Value -> IO Bool
touched api scales scope desired = do
  root <- collection api (namespace scope) (apiVersion desired) (kind desired)
  drained <- readIORef scales
  live <- trySync (lookupObject api (root <> "/" <> name desired))
  pure $ case live of
    Right (Just v) -> terminating v || Map.member (uid v) drained
    _ -> True

ephemeral :: Value -> Bool
ephemeral v = any (\p -> any (\vol -> field vol "ephemeral" /= Null) (items (at v (p ++ ["volumes"])))) [["spec"], ["spec", "template", "spec"], ["spec", "jobTemplate", "spec", "template", "spec"]]

listObjects :: API -> Text -> IO [Value]
listObjects api root = do
  listing <- get api root
  case field listing "items" of
    Array _ | txt listing ["metadata", "continue"] == "" -> pure (items (field listing "items"))
    _ -> fail "Incomplete Kubernetes list"

-- Workloads whose withdrawal takes care of their children. Only a
-- retirement withdraws a StatefulSet.
workload :: Value -> Bool
workload v = (apiVersion v, kind v) `elem` [("apps/v1", "Deployment"), ("apps/v1", "DaemonSet"), ("batch/v1", "Job"), ("batch/v1", "CronJob"), ("apps/v1", "StatefulSet")]

-- A Deployment's ReplicaSets and Pods, the Pods of a DaemonSet, a Job or a
-- StatefulSet, a CronJob's Jobs with their Pods. A deletion orphans them,
-- and the publisher removes all but the stopped ReplicaSets itself.
data Children = Children {replicaSets :: [Value], jobs :: [Value], pods :: [Value]}

-- Fails if the withdrawal could interrupt a Job or, unless a retirement
-- names the workload by its UID, lose storage. The claims of a
-- StatefulSet's templates stay either way: the set is deleted with orphan
-- propagation, never scaled down. Changes nothing.
inspect :: API -> Bool -> Text -> Text -> Value -> IO Children
inspect api confirmed ns path v = do
  found <- case kind v of
    "Deployment" -> do
      sets <- controlled api ns "apps/v1" "ReplicaSet" [v]
      Children sets [] <$> controlled api ns "v1" "Pod" sets
    "CronJob" -> do
      runs <- controlled api ns "batch/v1" "Job" [v]
      Children [] runs <$> controlled api ns "v1" "Pod" runs
    k | k `elem` ["DaemonSet", "Job", "StatefulSet"] -> Children [] [] <$> controlled api ns "v1" "Pod" [v]
    _ -> pure (Children [] [] [])
  forM_ ([v | kind v == "Job"] ++ jobs found) $ \job ->
    unless (finished job || not (any (controlledBy [job]) (pods found))) $
      fail ("Job " ++ T.unpack (name job) ++ " is running. Withdraw " ++ T.unpack path ++ " once it has finished.")
  claims <- if confirmed || null (pods found) then pure [] else collection api ns "v1" "PersistentVolumeClaim" >>= listObjects api
  let podIds = Set.fromList (map uid (pods found))
      referencesPod claim = any (\ref -> txt ref ["uid"] `Set.member` podIds) (items (field (metadata claim) "ownerReferences"))
  when (not confirmed && (any ephemeral (v : replicaSets found ++ jobs found ++ pods found) || any referencesPod claims)) $
    fail ("Review storage before retiring " ++ T.unpack path)
  pure found
  where
    finished job = any (\c -> txt c ["type"] `elem` ["Complete", "Failed"] && txt c ["status"] == "True") (items (at job ["status", "conditions"]))

-- The objects of a kind in the namespace that one of these parents controls.
controlled :: API -> Text -> Text -> Text -> [Value] -> IO [Value]
controlled api ns version k parents
  | null parents = pure []
  | otherwise = filter (controlledBy parents) <$> (collection api ns version k >>= listObjects api)

-- Whether one of these objects controls this object.
controlledBy :: [Value] -> Value -> Bool
controlledBy parents x = any (\ref -> field ref "controller" == Bool True && txt ref ["uid"] `elem` map uid parents) (items (field (metadata x) "ownerReferences"))

-- Orphaning an active Deployment would leave its ReplicaSets serving.
-- Scale the exact observed generation down through the normal controllers
-- first. The subsequent orphan delete keeps unrelated dependents intact.
drain :: API -> Scales -> Bool -> Text -> Text -> Value -> IO ()
drain api scales confirmed ns path v = do
  found <- inspect api confirmed ns path v
  when (kind v == "Deployment") $ do
    let stopped r =
          at r ["spec", "replicas"] == Number 0
            && at r ["status", "observedGeneration"] == field (metadata r) "generation"
            && at r ["status", "replicas"] `elem` [Null, Number 0]
    unless (at v ["spec", "replicas"] == Number 0) (scale api scales path v (Number 0))
    stopping <- filterM (fmap not . overdue) (pods found)
    unless (null stopping && all stopped (v : replicaSets found)) (retry ("Waiting for Deployment to stop at " ++ T.unpack path))

-- A Pod that outlives its grace period is on a node that is down or cannot
-- stop it. It terminates once the node returns, and nothing waits for it.
overdue :: Value -> IO Bool
overdue pod = do
  now <- getCurrentTime
  pure (maybe False (\deadline -> diffUTCTime now deadline > 60) (iso8601ParseM (T.unpack (txt pod ["metadata", "deletionTimestamp"]))))

-- Once their parent is being deleted: the Pods of a DaemonSet or a retired
-- StatefulSet stop here, a finished Job's Pods and a CronJob's Jobs go. A
-- Deployment's ReplicaSets have stopped and hold nothing. Orphans carry no
-- idr.io/state, so no later run finds them: each gets its deletion before
-- anything waits, and nothing waits for the Pods to terminate.
-- A Pod takes along what exists for it alone, such as the claims of its
-- ephemeral volumes.
removeChildren :: API -> Text -> Children -> IO ()
removeChildren api ns found = do
  unless (null (jobs found)) $ do
    jobRoot <- collection api ns "batch/v1" "Job"
    removeAll "Orphan" jobRoot (jobs found)
  unless (null (pods found)) $ do
    podRoot <- collection api ns "v1" "Pod"
    removeAll "Background" podRoot (pods found)
  where
    -- Orphaning changes every child, so the preconditions come from a fresh
    -- list. Children missing from it are gone. After a conflict, the next
    -- round lists again for those that remain.
    removeAll propagation root children = untilReady $ do
      current <- Map.fromList . map (\v -> (uid v, v)) <$> listObjects api root
      conflicts <- forM (mapMaybe ((`Map.lookup` current) . uid) children) $ \live ->
        (False <$ discard api propagation root live) `catch` \(Pending _) -> pure True
      when (or conflicts) (retry ("Conflicting changes to the children of a withdrawn workload in " ++ T.unpack ns))

scale :: API -> Scales -> Text -> Value -> Value -> IO ()
scale api scales path v replicas = do
  let test key value = object ["op" .= String "test", "path" .= String ("/metadata/" <> key), "value" .= value]
      change = object ["op" .= String "replace", "path" .= String "/spec/replicas", "value" .= replicas]
      target = path <> "/scale"
      draining = replicas == Number 0
  -- A timeout or a lost response can follow a committed write. Forget
  -- the attempt only after an explicit rejection.
  when draining (modifyIORef' scales (Map.insert (uid v) (DrainScale (rv v) (at v ["spec", "replicas"]))))
  result@(status, _) <- request api Patch target (toJSON [test "uid" (uid v), test "resourceVersion" (rv v), change])
  when (draining && status >= 400 && status < 500 && status /= 408) (modifyIORef' scales (Map.delete (uid v)))
  void (writeResult Patch target result)

data Removal = Removal Scope Text Value Bool

-- Complete every drain before deleting even the first credential-bearing
-- object. A later rollback must never substitute a new object for its UID.
cleanup :: API -> Plan -> UIDs -> Scales -> IO ()
cleanup api plan pins scales = do
  let expected = owner plan
      pin scope v = Map.lookup (objectID (namespace scope) v) pins
      sensitive (Removal scope _ v _) = isJust (pin scope v) || (apiVersion v == "v1" && kind v == "Secret")
  candidates <- concat <$> mapM (withdrawals api expected) (scopes plan)
  let process deleting (Removal scope root original automatic) = do
        let path = root <> "/" <> name original
            ns = namespace scope
        retryFrom (Just original) (lookupObject api path) $ traverse $ \v -> do
          verifyScope api expected scope
          unless
            (uid original == uid v && independent v && annotation v "idr.io/state" == annotation original "idr.io/state" && (not automatic || removable v))
            (fail ("Removal precondition changed at " ++ T.unpack path))
          forM_ (pin scope v) $ \ident ->
            unless (ident == uid v && annotation v "idr.io/state" == expected) (fail ("Credential identity changed at " ++ T.unpack path))
          unless (terminating v || (deleting && rv v == rv original)) $
            when (automatic || workload v) $
              drain api scales (not automatic) ns path v
          when deleting $ do
            -- Until the garbage collector has orphaned them, a terminating
            -- workload still shows its children.
            left <- if automatic || workload v then inspect api (not automatic) ns path v else pure (Children [] [] [])
            discard api "Orphan" root v
            removeChildren api ns left
            awaitRemoval api root v
          pure (Removal scope root v automatic)
  -- Find every blocker before the first application stops. A withdrawal that
  -- cannot finish must not interrupt anything. Each drain checks again.
  forM_ candidates $ \(Removal scope root v automatic) ->
    when (not (terminating v) && (automatic || workload v)) $
      void (inspect api (not automatic) (namespace scope) (root <> "/" <> name v) v)
  prepared <- catMaybes <$> mapM (process False) candidates
  mapM_ (process True) (sortOn sensitive prepared)

withdrawals :: API -> Text -> Scope -> IO [Removal]
withdrawals api expected scope = do
  let ns = namespace scope
      desired = Set.fromList (map identity (resources scope) ++ [(fst (T.breakOnEnd "/" (apiVersion r)), kind r, txt r ["name"]) | r <- retire scope])
  automatic <- forM (if T.null ns then [] else stateless) $ \(version, k, _) -> do
    root <- collection api ns version k
    entries <- listObjects api root
    let (pruned, kept) =
          partition
            removable
            [ v
            | entry <- entries,
              let v = put "apiVersion" (String version) (put "kind" (String k) entry),
              -- Admitted writers keep what they created here, as does whoever
              -- had the namespace before.
              Kernel.prune (txt v ["metadata", "namespace"] == ns) (Set.notMember (identity v) desired) (independent v) (annotation v "idr.io/state" == expected)
            ]
    forM_ kept $ \v -> logLine ("Keeping undeclared " ++ T.unpack (root <> "/" <> name v) ++ ". Review before retiring UID " ++ T.unpack (uid v))
    pure [Removal scope root v True | v <- pruned]
  explicit <- forM (retire scope) $ \entry -> do
    root <- collection api ns (apiVersion entry) (kind entry)
    existing <- lookupObject api (root <> "/" <> txt entry ["name"])
    forM existing $ \v -> do
      unless
        (uid v == txt entry ["uid"] && independent v && annotation v "idr.io/state" == expected)
        (fail ("Retirement identity mismatch for " ++ T.unpack (name v)))
      pure (Removal scope root v False)
  pure (concat automatic ++ [v | Just v <- explicit])

remove :: API -> Text -> Value -> IO ()
remove api root v = discard api "Orphan" root v >> awaitRemoval api root v

awaitRemoval :: API -> Text -> Value -> IO ()
awaitRemoval api root v = do
  let path = root <> "/" <> name v
  untilReady $ do
    remaining <- lookupObject api path
    forM_ remaining $ \live -> do
      unless (uid live == uid v) (fail ("Replacement during retirement of " ++ T.unpack path))
      left <- if kind v == "Pod" then overdue live else pure False
      unless left (retry ("Waiting for retirement of " ++ T.unpack path))

-- Requests the deletion without waiting for it to complete.
discard :: API -> Text -> Text -> Value -> IO ()
discard api propagation root v = do
  unless (all segment [name v, uid v, rv v]) (fail "Missing delete precondition")
  let path = root <> "/" <> name v
      options = object ["apiVersion" .= String "v1", "kind" .= String "DeleteOptions", "propagationPolicy" .= propagation, "preconditions" .= object ["uid" .= uid v, "resourceVersion" .= rv v]]
  unless (terminating v) $ do
    result@(status, reply) <- request api Delete path options
    -- Gone since it was read.
    unless (status == 404 && txt reply ["details", "name"] == name v) $ do
      _ <- writeResult Delete path result
      changed api "removed" path
