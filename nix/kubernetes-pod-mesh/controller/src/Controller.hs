{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Keeps bindings approved, their Pods current and the registry complete. All
-- state is in the cluster: a new replica goes on where the last one stopped.
module Controller (run, heartbeat) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async, async, cancel, race_)
import Control.Concurrent.STM
import Control.Monad (forM_, forever, unless, void, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as B
import Data.IORef
import Data.List (find, isInfixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import Decide
import Election (held)
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Kubernetes.Client (Body (..), Change (Alive, Gone, Listed, Put), Client, at, follow, text)
import IDR.Kubernetes.Client qualified as API
import Metrics
import Objects hiding (Change)
import Settings
import System.CPUTime (getCPUTime)
import System.Directory (renameFile)

-- A collection that a watch keeps current, nothing before its first list.
type Feed = TVar (Maybe (Map Text Value))

data State = State
  { client :: Client,
    settings :: Settings,
    templates, bindings :: Feed,
    -- | The Pods, requests and deployments of bound namespaces, by their path.
    scoped :: IORef (Map (Text, [(Text, Text)]) (Async (), Feed)),
    dirty :: TVar (Set Text),
    -- | When to look at a binding again without a change.
    alarms :: IORef (Map Text UTCTime),
    -- | Live namespace UIDs and when they were read.
    namespaces :: IORef (Map Text (UTCTime, Maybe Text)),
    -- | The registry as this replica last left it.
    registry :: IORef (Maybe (Map Text Text)),
    stats :: IORef Stats
  }

base :: Text
base = "/apis/idr.io/v1/"

run :: Settings -> Client -> IO ()
run settings client = do
  s <- State client settings <$> newTVarIO Nothing <*> newTVarIO Nothing <*> newIORef Map.empty <*> newTVarIO Set.empty <*> newIORef Map.empty <*> newIORef Map.empty <*> newIORef Nothing <*> newIORef noStats
  let watched feed path changed = follow client path [] (observe feed changed)
      everything _ = readTVar s.bindings >>= mapM_ (markAll s . Map.elems)
  race_ (watched s.templates (base <> "podmeshtemplates") everything) $
    race_ (watched s.bindings (base <> "podmeshbindings") (markAll s)) $
      race_ (metrics s) (loop s)

markAll :: State -> [Value] -> STM ()
markAll s vs = modifyTVar' s.dirty (Set.union (Set.fromList (map (`meta` "name") vs)))

-- Applies a change and reports the objects that it touched.
observe :: Feed -> ([Value] -> STM ()) -> API.Change -> IO ()
observe feed touched change = atomically $ case change of
  Listed vs -> do
    before <- readTVar feed
    writeTVar feed (Just (Map.fromList [(key v, v) | v <- vs]))
    touched (vs ++ maybe [] Map.elems before)
  Put v -> modifyTVar' feed (fmap (Map.insert (key v) v)) >> touched [v]
  Gone v -> do
    modifyTVar' feed (fmap (Map.delete (key v)))
    rest <- readTVar feed
    -- What it occupied may be free for others.
    touched (v : maybe [] Map.elems rest)
  Alive -> pure ()
  where
    key v = meta v "uid"

-- Shows the mesh that this replica reaches the API. Only such a replica can
-- get the lease, so each one does this, also while it waits.
heartbeat :: Settings -> Client -> IO a
heartbeat settings client = forever $ do
  answer <- trySync (API.request client "GET" (base <> "podmeshregistries/" <> registryName) [] None)
  case answer of
    Right (200, _) -> writeFile settings.readyFile ""
    Right (code, _) -> logLine ("Cannot read the registry of bindings: HTTP " ++ show code)
    Left e -> logLine (describe e)
  threadDelay 10_000_000

registryName :: Text
registryName = "approved"

loop :: State -> IO ()
loop s = do
  -- The lists arrive once. Nothing is decided on a part of them.
  atomically $ do
    known <- (,) <$> readTVar s.templates <*> readTVar s.bindings
    when (incomplete known) retry
  resync <- newIORef =<< getMonotonicTime
  forever $ do
    due <- nextAlarm s
    timer <- registerDelay due
    atomically $ do
      names <- readTVar s.dirty
      rung <- readTVar timer
      unless (rung || not (Set.null names)) retry
    -- A rollout changes many objects at once.
    threadDelay 100_000
    now <- getCurrentTime
    clock <- getMonotonicTime
    last' <- readIORef resync
    let full = clock - last' > 600
    when full (writeIORef resync clock >> writeIORef s.registry Nothing)
    names <- atomically (swapTVar s.dirty Set.empty)
    late <- Map.keysSet . Map.filter (<= now) <$> readIORef s.alarms
    modifyIORef' s.alarms (`Map.withoutKeys` late)
    known <- Map.fromList . map (\v -> (meta v "name", v)) . maybe [] Map.elems <$> readTVarIO s.bindings
    follows s (Map.elems known)
    forM_ (Set.toList (if full then Map.keysSet known else Set.union names late)) $ \name ->
      forM_ (Map.lookup name known) $ \v -> do
        begin <- getMonotonicTime
        outcome <- trySync (reconcile s v)
        end <- getMonotonicTime
        modifyIORef' s.stats (reconciled (either (const True) (const False) outcome) (end - begin))
        case outcome of
          Right () -> pure ()
          -- An object changed after this view of it. The next one decides.
          Left e | "HTTP 409" `isInfixOf` describe e -> wakeAt s name (addUTCTime 1 now)
          Left e -> logLine (T.unpack name ++ ": " ++ describe e) >> wakeAt s name (addUTCTime 5 now)
  where
    incomplete (a, b) = isNothing a || isNothing b

-- Wake periodically even without alarms to resynchronize the registry.
nextAlarm :: State -> IO Int
nextAlarm s = do
  now <- getCurrentTime
  alarms <- readIORef s.alarms
  let seconds = minimum (30 : map (max 0 . realToFrac . (`diffUTCTime` now)) (Map.elems alarms)) :: Double
  pure (ceiling (seconds * 1_000_000))

wakeAt :: State -> Text -> UTCTime -> IO ()
wakeAt s name time = modifyIORef' s.alarms (Map.insertWith min name time)

podsOf, requestsOf, deploymentOf :: Binding -> (Text, [(Text, Text)])
podsOf b = ("/api/v1/namespaces/" <> b.spec.namespace <> "/pods", [("fieldSelector", "spec.serviceAccountName=" <> b.spec.serviceAccountName)])
requestsOf b = (base <> "namespaces/" <> b.spec.namespace <> "/podreplacements", [])
deploymentOf b = ("/api/v1/namespaces/" <> b.spec.namespace <> "/configmaps", [("fieldSelector", "metadata.name=idr-deployment")])

-- Watches what the approved bindings need, and nothing else. Bindings of one
-- namespace share its requests and deployments.
follows :: State -> [Value] -> IO ()
follows s vs = do
  let wanted = Map.fromListWith (++) [(source b, [b.name]) | Right b <- map binding vs, b.finalized, source <- [podsOf, requestsOf, deploymentOf]]
  running <- readIORef s.scoped
  mapM_ (cancel . fst) (Map.withoutKeys running (Map.keysSet wanted))
  started <- Map.traverseWithKey start (Map.withoutKeys wanted (Map.keysSet running))
  writeIORef s.scoped (Map.union (Map.restrictKeys running (Map.keysSet wanted)) started)
  where
    start (path, query) _ = do
      feed <- newTVarIO Nothing
      thread <- async (follow s.client path query (observe feed (const (markNamespace path))))
      pure (thread, feed)
    markNamespace path = do
      known <- maybe [] Map.elems <$> readTVar s.bindings
      markAll s [v | v <- known, ("/namespaces/" <> text v ["spec", "namespace"] <> "/") `T.isInfixOf` path]

contents :: State -> (Text, [(Text, Text)]) -> IO (Maybe [Value])
contents s source = do
  found <- Map.lookup source <$> readIORef s.scoped
  maybe (pure Nothing) (fmap (fmap Map.elems) . readTVarIO . snd) found

reconcile :: State -> Value -> IO ()
reconcile s v = do
  b <- either (\e -> fail ("Unreadable binding: " ++ e)) pure (binding v)
  let path = base <> "podmeshbindings/" <> b.name
  now <- posixSecondsToUTCTime . fromInteger . floor . utcTimeToPOSIXSeconds <$> getCurrentTime
  known <- mapMaybe (either (const Nothing) Just . binding) . maybe [] Map.elems <$> readTVarIO s.bindings
  available <- mapMaybe (either (const Nothing) Just . Objects.template) . maybe [] Map.elems <$> readTVarIO s.templates
  namespace <- liveNamespace s now (not (isJust b.status.approval)) b.spec.namespace
  -- A namespace that is gone took its Pods along.
  observed <- if namespace == Just b.spec.namespaceUID then contents s (podsOf b) else pure (Just [])
  requested <- contents s (requestsOf b)
  deployed <- fromMaybe [] <$> contents s (deploymentOf b)
  let chosen = find ((== b.spec.template) . (.name)) available
      world =
        World
          { now,
            template = chosen,
            namespace,
            others = filter ((/= b.name) . (.name)) known,
            services = Map.fromList [(t.name, t.spec.serviceID) | t <- available],
            proven = False,
            pods = map pod <$> observed,
            requests = map request <$> requested,
            tokens = ownToken b : [text d ["data", "declaration"] <> " " <> text d ["data", "token"] | d <- take 1 deployed]
          }
  proven <- if needsProof world b then prove s b (maybe "" (.spec.admission) chosen) else pure False
  let verdict = decide world {proven} b
      revisionOf = fmap (\a -> b.uid <> "/" <> a.revision) verdict.status.approval
      finalizers = array (at v ["metadata", "finalizers"]) ++ [String finalizer]
  if isJust verdict.status.approval && not b.finalized && not b.deleting
    then -- The answer brings the binding back here.
      write s "finalizer" "PATCH" path [] (MergePatch (object ["metadata" .= object ["resourceVersion" .= meta v "resourceVersion", "finalizers" .= finalizers]])) >>= remember s v
    else settle b path verdict revisionOf
  where
    settle b path verdict revisionOf = do
      now <- getCurrentTime
      -- The registry may know a binding before its Pods can be marked, but
      -- must not forget one that still gives marks.
      when (isJust revisionOf) (register s b.name revisionOf)
      when (toJSON verdict.status /= toJSON b.status) $ do
        let next = case v of
              Object o -> Object (KeyMap.insert "status" (toJSON verdict.status) o)
              _ -> v
        write s "status" "PUT" (path <> "/status") [] (JSON next) >>= remember s v
        announce b verdict.status
        -- A service that this binding gave up may be free for another.
        when (isJust b.status.approval && isNothing verdict.status.approval) $
          atomically (readTVar s.bindings >>= mapM_ (markAll s . Map.elems))
      when (revisionOf == Nothing) (register s b.name Nothing)
      mapM_ (act s b path) verdict.actions
      forM_ verdict.wake $ \delay -> wakeAt s b.name (addUTCTime delay now)

-- The last repeated deployment of the declaration that is in effect.
ownToken :: Binding -> Text
ownToken b = if (b.declaration <> " ") `T.isPrefixOf` b.retry then b.retry else b.declaration <> " "

announce :: Binding -> Status -> IO ()
announce b next = forM_ (fromMaybe [] next.conditions) $ \c ->
  unless (any (\o -> o.kind == c.kind && o.status == c.status && o.reason == c.reason) (fromMaybe [] b.status.conditions)) $
    logLine (T.unpack (T.unwords (filter (not . T.null) [b.name, c.kind, c.status, c.reason, c.message])))

act :: State -> Binding -> Text -> Action -> IO ()
act s b path action = case action of
  Create p mode generation ->
    void . write s "replacement" "POST" collection [] . JSON $
      object
        [ "apiVersion" .= String "idr.io/v1",
          "kind" .= String "PodReplacement",
          "metadata"
            .= object
              [ "name" .= requestName p,
                "namespace" .= b.spec.namespace,
                -- Kubernetes removes what a deleted binding leaves behind.
                "ownerReferences" .= [object ["apiVersion" .= String "idr.io/v1", "kind" .= String "PodMeshBinding", "name" .= b.name, "uid" .= b.uid, "controller" .= True]]
              ],
          "spec" .= object ["pod" .= object ["name" .= p.name, "uid" .= p.uid], "requester" .= String "pod-mesh", "generation" .= generation, "mode" .= mode]
        ]
  Cancel r -> void (write s "replacement" "DELETE" (collection <> "/" <> r.name) [] (JSON (object ["preconditions" .= object ["uid" .= r.uid]])))
  Finalize -> do
    (code, live) <- API.request s.client "GET" path [] None
    when (code == 200 && meta live "uid" == b.uid) $ do
      let rest = filter (/= String finalizer) (array (at live ["metadata", "finalizers"]))
      void (write s "finalizer" "PATCH" path [] (MergePatch (object ["metadata" .= object ["resourceVersion" .= meta live "resourceVersion", "finalizers" .= rest]])))
  where
    collection = fst (requestsOf b)

-- Every write needs the lease, and an object that changed meanwhile keeps
-- its change: its watch brings the binding back here.
write :: State -> Text -> B.ByteString -> Text -> [(Text, Text)] -> Body -> IO Value
write s kind verb path query body = do
  leader <- held
  unless leader (fail "Lost the controller lease")
  (code, answer) <- API.request s.client verb path query body
  modifyIORef' s.stats (wrote kind)
  if code `elem` [200, 201, 202] || (verb == "DELETE" && code == 404) || (verb == "POST" && code == 409)
    then pure answer
    else fail (T.unpack path ++ ": HTTP " ++ show code ++ " " ++ T.unpack (text answer ["message"]))

-- Later decisions see an answer before the watch repeats it. A watch that is
-- already ahead of the answer would not deliver the later version again.
remember :: State -> Value -> Value -> IO ()
remember s before v = atomically (modifyTVar' s.bindings (fmap (Map.adjust (\known -> if meta known "resourceVersion" == meta before "resourceVersion" then v else known) (meta v "uid"))))

-- The policies refuse this dry run with their own digest.
prove :: State -> Binding -> Text -> IO Bool
prove s b digest' = do
  (_, answer) <- API.request s.client "PATCH" (base <> "podmeshbindings/" <> b.name) [("dryRun", "All")] (MergePatch (object ["metadata" .= object ["annotations" .= object [Key.fromText probeKey .= String "1"]]]))
  pure (digest' /= "" && (probeKey <> ":" <> digest') `T.isInfixOf` text answer ["message"])

liveNamespace :: State -> UTCTime -> Bool -> Text -> IO (Maybe Text)
liveNamespace s now strict name = do
  seen <- Map.lookup name <$> readIORef s.namespaces
  case seen of
    Just (read', uid) | not strict && diffUTCTime now read' < 60 -> pure uid
    _ -> do
      (code, v) <- API.request s.client "GET" ("/api/v1/namespaces/" <> name) [] None
      uid <- case code of
        200 -> pure (Just (meta v "uid"))
        404 -> pure Nothing
        _ -> fail ("Cannot read namespace " ++ T.unpack name ++ ": HTTP " ++ show code)
      modifyIORef' s.namespaces (Map.insert name (now, uid))
      pure uid

-- Admission compares the marks of new Pods with this object.
register :: State -> Text -> Maybe Text -> IO ()
register s name entry = do
  let path = base <> "podmeshregistries/" <> registryName
  known <- readIORef s.registry
  unless (fmap (Map.lookup name) known == Just entry) $ do
    (code, live) <- API.request s.client "GET" path [] None
    when (code /= 200) (fail ("Cannot read the registry of bindings: HTTP " ++ show code))
    present <- maybe [] Map.elems <$> readTVarIO s.bindings
    let entries = case fromJSON (at live ["bindings"]) of
          Success m -> m
          Error _ -> Map.empty
        names = Set.fromList (map (`meta` "name") present)
        next = Map.alter (const entry) name (Map.restrictKeys entries (Set.insert name names))
        updated = case live of
          Object o -> Object (KeyMap.insert "bindings" (toJSON next) o)
          _ -> live
    unless (next == entries) (void (write s "registry" "PUT" path [] (JSON updated)))
    writeIORef s.registry (Just next)

-- A slow or failed metrics write must not delay approval or rotation.
metrics :: State -> IO ()
metrics s = do
  atomically (readTVar s.bindings >>= check . isJust)
  forever $ do
    trySync (publish s) >>= either (logLine . describe) pure
    threadDelay 30_000_000

publish :: State -> IO ()
publish s = do
  now <- getCurrentTime
  cpu <- getCPUTime
  known <- mapMaybe (either (const Nothing) Just . binding) . maybe [] Map.elems <$> readTVarIO s.bindings
  stats <- readIORef s.stats
  let file = s.settings.metricsFile
  B.writeFile (file ++ ".new") (render now (fromInteger cpu / 1e12) stats known)
  renameFile (file ++ ".new") file
