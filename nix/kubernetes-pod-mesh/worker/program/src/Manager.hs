{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- One manager per worker, for all of its attached Pods. It decides from the
-- API server's current objects and asks the host helper for what needs root.
module Manager (main) where

import Control.Applicative ((<|>))
import Control.Concurrent (forkFinally, forkIO, threadDelay)
import Control.Concurrent.Async (Async, async, cancel, mapConcurrently_, race_)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM
import Control.Exception (bracket_, finally, onException)
import Control.Monad (forM, forM_, forever, unless, void, when)
import Cri (Container (..), Cri)
import Cri qualified
import Csi qualified
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Function (fix)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock (getCurrentTime)
import Dns qualified
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (encodeState, readSaved)
import IDR.Kubernetes.Client (Body (StrategicPatch), Change (..), Client, Endpoint (Endpoint))
import IDR.Kubernetes.Client qualified as Kube
import Linux (watchEvents)
import MAlonzo.Code.ForeignPolicy qualified as Safe
import Metrics hiding (add)
import Network.Socket (SockAddr (SockAddrUnix), Socket, SocketType (SeqPacket), close, defaultProtocol, listen, mkSocket)
import Network.Socket qualified as N
import Objects
import Progress
import Protocol
import Settings
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.Environment (lookupEnv)
import System.FilePath (takeFileName, (<.>), (</>))
import System.Posix.IO (closeFd)
import System.Posix.Types (Fd (..))
import System.Systemd.Daemon (notify, notifyReady)
import System.Systemd.Daemon.Fd qualified as Systemd
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Attached = Attached
  { record :: Sandbox,
    view :: Maybe Dns.View,
    address :: Maybe Text,
    registered :: Bool,
    -- Since when, in monotonic seconds, the registration has been missing.
    missingSince :: Maybe Double,
    bundle :: Maybe Bundle,
    resolver :: Maybe Dns.Resolver,
    readiness :: Text,
    revoked :: Bool
  }

-- The CA bundle that netd composed for an attachment.
data Bundle = Bundle {generation :: Text, adopted :: Bool, missing :: [Text], certificates :: [Text], bundle :: Text}
  deriving (Eq, Show)

data Looked = Looked {view :: Maybe Object, registered :: Bool, trust :: Maybe Bundle}

instance FromJSON Bundle where
  parseJSON = withObject "trust" $ \o -> do
    found <- o .:? "certificates" .!= Map.empty
    Bundle <$> o .: "generation" <*> o .: "adopted" <*> o .: "missing" <*> pure (sort (concat (Map.elems (found :: Map Text [Text])))) <*> o .: "bundle"

instance FromJSON Looked where
  parseJSON = withObject "attachment" $ \o -> Looked <$> o .:? "view" <*> o .: "registered" <*> o .:? "trust"

data Supply = Supplied {generation :: Text, content :: B.ByteString}

data Env = Env
  { settings :: Settings,
    metrics :: Metrics,
    client :: Client,
    cri :: Cri,
    node :: Text,
    stateDirectory :: FilePath,
    -- The mesh lease of each template's etcd cluster, in seconds.
    leases :: Map Text Double,
    -- Nothing until the first complete list.
    pods :: TVar (Maybe (Map Text Pod)),
    bindings :: TVar (Maybe (Map Text Binding)),
    secrets :: TVar (Map (Text, Text) (Async (), TVar (Maybe SecretVersion))),
    attached :: TVar (Map Text Attached),
    starting :: TVar (Map Text Text),
    -- Recorded sandboxes that the manager has yet to take up, with their
    -- stored sockets.
    unrestored :: TVar (Map Text (Sandbox, [Fd])),
    supplies :: TVar (Map (Text, Text) Supply),
    progress :: TVar (Map Text PodState),
    saving :: MVar (),
    -- Deliveries and waits that run beside the reconciliation, by Pod and item.
    tasks :: TVar (Set (Text, Text)),
    permits :: TVar Int,
    queue :: TVar (Set Text),
    active :: TVar (Set Text),
    written :: TVar (Map Text (Map Text Condition)),
    -- What the view volumes hold, to leave unchanged ones alone.
    projected :: TVar (Map Volume (Maybe Text, Maybe Text)),
    plugin :: TVar Bool,
    -- When each watch last heard from the API server.
    heard :: TVar (Map Text Double),
    -- The worker's namespaces that the plugin sockets belong to.
    generation :: TVar (Maybe Text)
  }

hostSocket :: Settings -> FilePath
hostSocket settings = settings.run </> "host.sock"

ask :: (FromJSON a) => Env -> HostRequest -> IO a
ask env = call 80 (hostSocket env.settings)

tell :: Env -> HostRequest -> IO ()
tell env request = command 80 (hostSocket env.settings) request []

-- Enrollment can take many minutes, so a reason is logged once, until another
-- one takes its place.
retrying :: String -> IO a -> IO a
retrying what action = go (1 :: Int) ""
  where
    go delay known =
      trySync action >>= \case
        Right value -> pure value
        Left err -> do
          let reason = describe err
          when (reason /= known) (logLine (what ++ ": " ++ reason))
          threadDelay (delay * 1000000)
          go (min 5 (delay * 2)) reason

main :: Settings -> FilePath -> IO ()
main settings directory = do
  metrics <- newMetrics
  inherited <- fromMaybe [] <$> Systemd.getActivatedSocketsWithNames
  let private = settings.run </> "manager"
  _ <- notifyReady
  node <- retrying "Worker identity" (renewIdentity settings private)
  rejected <- newEmptyTMVarIO
  let wake = atomically (void (tryPutTMVar rejected ()))
      -- After a long absence kubelet can still be replacing an expired
      -- certificate. Coalesce refusals from the watches and volume mounts.
      refreshIdentity = do
        threadDelay 5000000
        void (timeout 295000000 (atomically (takeTMVar rejected)))
        void (renewIdentity settings private)
      pem = private </> "node.pem"
  client <- retrying "Kubernetes client" $ Kube.onUnauthorized wake <$> Kube.newClient (Endpoint settings.api.server settings.api.tlsServerName settings.api.caFile pem pem)
  forM_ ["pods", "credentials"] $ \d -> createDirectoryIfMissing True (directory </> d)
  leases <- lookupEnv "IDR_POD_MESH_LEASES" >>= maybe (pure Map.empty) (either fail pure . eitherDecodeStrict . T.encodeUtf8 . T.pack)
  env <-
    Env settings metrics client (Cri.newCri (private </> "cri.sock")) node directory leases
      <$> newTVarIO Nothing
      <*> newTVarIO Nothing
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newMVar ()
      <*> newTVarIO Set.empty
      <*> newTVarIO 16
      <*> newTVarIO Set.empty
      <*> newTVarIO Set.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
      <*> newTVarIO False
      <*> newTVarIO Map.empty
      <*> newTVarIO Nothing
  mapM_ (hear env) ["pods", "bindings"]
  loadSupplies env
  loadProgress env
  retrying "Attached Pods" (restore env [(name, fd) | (fd, name) <- inherited, name /= "add"])
  adding <- maybe (fail "No socket for the CNI plugin") (\(Fd fd) -> mkSocket fd) (lookup "add" [(name, fd) | (fd, name) <- inherited])
  control <- listenLocal (private </> "control.sock")
  mapConcurrently_
    supervise
    ( [ ("CNI requests", accepting adding (const True) (\c -> serveOne 115 c (\request fds -> (Null, []) <$ add env request fds) `finally` close c) (void . forkLogged)),
        ("Control requests", accepting control (== 0) (\c -> serveOne longestRequest c (\request _ -> (,[]) <$> controlled env request) `finally` close c) (void . forkLogged)),
        ("Runtime connections", Cri.serveRuntime (hostSocket settings) (private </> "cri.sock")),
        ("CSI", Csi.serve (private </> "csi.sock") (Csi.Publish node (publish env) (unpublish env) (atomically . writeTVar env.plugin))),
        ("Kubelet plugin sockets", pluginSockets env (private </> "csi.sock")),
        ("Pods", Kube.follow client "/api/v1/pods" [("fieldSelector", "spec.nodeName=" <> node)] (podChange env)),
        ("Bindings", Kube.follow client "/apis/idr.io/v1/podmeshbindings" [] (bindingChange env)),
        ("Container events", Cri.followEvents env.cri (\uid -> do wanted <- Map.member uid <$> readTVarIO env.progress; when wanted (enqueue env [uid])) >> threadDelay 1000000),
        ("Mesh changes", watchMesh env),
        ("Orphans", orphans env),
        ("Resynchronization", threadDelay 300000000 >> refreshAll env),
        ("Restoration", threadDelay 15000000 >> adopt env),
        ("Identity", refreshIdentity),
        ("Metrics", exportMetrics env settings.metricsFile >> threadDelay 15000000)
      ]
        ++ [("Node capacity", Kube.follow client "/api/v1/nodes" [("fieldSelector", "metadata.name=" <> node)] (capacityChange env)) | settings.scheduleCapacity]
        ++ replicate 16 ("Reconciliation", worker env)
    )
  where
    -- The largest `reload.timeoutSeconds`, 3600, and what the client adds.
    longestRequest = 4000
    supervise (what, action) = forever $ do
      result <- trySync action
      either (\err -> logLine (what ++ ": " ++ describe err) >> threadDelay 2000000) (const (pure ())) result

forkLogged :: IO () -> IO ()
forkLogged action = void (forkFinally action (either (logLine . describe) pure))

listenLocal :: FilePath -> IO Socket
listenLocal path = do
  removeIfExists path
  sock <- N.socket N.AF_UNIX SeqPacket defaultProtocol
  N.bind sock (SockAddrUnix path)
  sock <$ listen sock 64

-- Certificate and key in one text, and the Node name.
data Identity' = Identity' Bytes Text | Pending String

instance FromJSON Identity' where
  parseJSON = withObject "identity" $ \o -> o .:? "waiting" >>= maybe (Identity' <$> o .: "credential" <*> o .: "node") (pure . Pending)

-- Kubelet renews the node's certificate. Every new API connection reads it.
renewIdentity :: Settings -> FilePath -> IO Text
renewIdentity settings private =
  call 15 (hostSocket settings) Identity >>= \case
    Pending what -> fail ("Waiting for " ++ what)
    Identity' (Bytes credential) node -> do
      let path = private </> "node.pem"
      previous <- readOptionalFile path
      when (previous /= Just credential) $ do
        file <- privateFile path
        write Atomic (Just 0o600) file credential
      pure node

-- Queue ------------------------------------------------------------------------

enqueue :: (Foldable f) => Env -> f Text -> IO ()
enqueue env uids = atomically (modifyTVar' env.queue (\q -> foldr Set.insert q uids))

worker :: Env -> IO ()
worker env = do
  uid <- atomically $ do
    waiting <- readTVar env.queue
    busy <- readTVar env.active
    case Set.lookupMin (Set.difference waiting busy) of
      Nothing -> retry
      Just uid -> do
        writeTVar env.queue (Set.delete uid waiting)
        writeTVar env.active (Set.insert uid busy)
        pure uid
  result <- trySync (timed env.metrics "reconcile" (within 120 (reconcile env uid)))
  atomically (modifyTVar' env.active (Set.delete uid))
  case result of
    Right () -> pure ()
    Left err -> do
      logLine ("Pod " ++ T.unpack uid ++ ": " ++ describe err)
      void (forkIO (threadDelay 5000000 >> enqueue env [uid]))

-- API objects ------------------------------------------------------------------

decoded :: (FromJSON a) => Value -> Maybe a
decoded = parseMaybe parseJSON

hear :: Env -> Text -> IO ()
hear env resource = getMonotonicTime >>= \now -> atomically (modifyTVar' env.heard (Map.insert resource now))

podChange :: Env -> Kube.Change -> IO ()
podChange env change = do
  hear env "pods"
  dirty <- atomically $ do
    previous <- readTVar env.pods
    let known = fromMaybe Map.empty previous
        next = case change of
          Listed values -> Map.fromList [(p.uid, p) | Just p <- map decoded values]
          Put value | Just p <- decoded value -> if maybe False ((> p.version) . (.version)) (Map.lookup p.uid known) then known else Map.insert p.uid p known
          Put value -> Map.delete (Kube.text value ["metadata", "uid"]) known
          Gone value -> Map.delete (Kube.text value ["metadata", "uid"]) known
          Alive -> known
    writeTVar env.pods (Just next)
    held <- heldPods env
    -- Ordinary Pods never reach the reconciliation.
    let relevant uid p = Set.member uid held || isJust p.marker
        touched = case change of
          Listed _ -> Map.keysSet (Map.filterWithKey relevant next) <> held
          Alive -> Set.empty
          _ -> Set.fromList [uid | (uid, p) <- Map.toList (Map.union (Map.difference next known) (Map.difference known next)), relevant uid p] <> Set.fromList [uid | (uid, p) <- Map.toList (Map.intersectionWith (,) known next) >>= \(uid, (a, b)) -> [(uid, b) | a /= b], relevant uid p]
    pure touched
  enqueue env dirty

heldPods :: Env -> STM (Set Text)
heldPods env = do
  found <- readTVar env.attached
  states <- readTVar env.progress
  -- A name server that outlived its Pod's record is kept without a Pod UID.
  -- No Pod having that UID does not mean that its Pod is gone.
  pure (Set.delete "" (Set.fromList [a.record.podUID | a <- Map.elems found]) <> Map.keysSet states)

bindingChange :: Env -> Kube.Change -> IO ()
bindingChange env change = do
  hear env "bindings"
  dirty <- atomically $ do
    previous <- readTVar env.bindings
    let known = fromMaybe Map.empty previous
        key value = Kube.text value ["metadata", "name"]
        outdated known' = case change of
          Put value -> older value known'
          Gone value -> older value known'
          _ -> False
        older value known' = fromMaybe False $ do
          held <- Map.lookup (key value) known'
          said <- readMaybe (T.unpack (Kube.text value ["metadata", "resourceVersion"]))
          pure (said < held.version)
        next = case change of
          Listed values -> Map.fromList [(b.name, b) | Just b <- map decoded values]
          -- A resumed watch can repeat what happened before the interruption.
          _ | outdated known -> known
          Put value -> maybe (Map.delete (key value) known) (\b -> Map.insert b.name b known) (decoded value)
          Gone value -> Map.delete (key value) known
          Alive -> known
        names = Set.fromList [name | name <- Set.toList (Map.keysSet known <> Map.keysSet next), Map.lookup name known /= Map.lookup name next]
    writeTVar env.bindings (Just next)
    held <- heldPods env
    live <- fromMaybe Map.empty <$> readTVar env.pods
    pure (if isNothing previous then held else Set.filter (\uid -> maybe False (\p -> Set.member (p.namespace <> "." <> p.account) names) (Map.lookup uid live)) held)
  enqueue env dirty

capacityChange :: Env -> Kube.Change -> IO ()
capacityChange env change = forM_ values $ \value ->
  when (Kube.at value ["status", "capacity", resource] /= String wanted) $ do
    let amount = object [resource .= wanted]
    void (patched env ("/api/v1/nodes/" <> env.node <> "/status") (object ["status" .= object ["capacity" .= amount, "allocatable" .= amount]]))
  where
    resource = "idr.io/pod-mesh"
    wanted = T.pack (show env.settings.capacity)
    values = case change of
      Listed found -> found
      Put value -> [value]
      _ -> []

patched :: Env -> Text -> Value -> IO Bool
patched env path body = do
  count env.metrics "api_patches_total" []
  (status, _) <- Kube.request env.client "PATCH" path [] (StrategicPatch body)
  case status of
    200 -> pure True
    _ | status `elem` [404, 409, 422] -> pure False
    _ -> fail ("PATCH " ++ T.unpack path ++ ": status " ++ show status)

fetch :: (FromJSON a) => Env -> Text -> IO (Maybe a)
fetch env path = do
  count env.metrics "api_reads_total" []
  (status, value) <- Kube.request env.client "GET" path [] Kube.None
  case status of
    200 -> maybe (fail ("Unreadable answer for " ++ T.unpack path)) (pure . Just) (decoded value)
    404 -> pure Nothing
    _ -> fail ("GET " ++ T.unpack path ++ ": status " ++ show status)

-- Authorization ----------------------------------------------------------------

-- What is both declared and approved. A withdrawal from either side applies
-- at once, and an addition only after both have it.
effective :: Binding -> Binding
effective b = case b.approval of
  Nothing -> b {credentials = Map.empty, trustContainers = [], rawNetworkContainers = []} :: Binding
  Just a ->
    b
      { credentials = Map.intersectionWith Safe.recipients b.credentials a.grants,
        trustContainers = b.trustContainers `Safe.recipients` a.trustContainers,
        rawNetworkContainers = b.rawNetworkContainers `Safe.recipients` a.rawNetworkContainers
      } ::
      Binding

-- Admission's mark identifies a binding. The Pod's own namespace and
-- account select the binding whose current grants we actually use.
authorize :: Settings -> Map Text Binding -> Pod -> Either Denial Grant
authorize settings bindings pod =
  case Safe.authorize evidence of
    Just why -> Left why
    Nothing -> maybe (Left (Revoked "Missing grant")) Right (Grant <$> binding <*> template)
  where
    binding = effective <$> Map.lookup (pod.namespace <> "." <> pod.account) bindings
    approval = binding >>= (.approval)
    template = binding >>= \b -> Map.lookup b.template settings.templates
    mark = case T.splitOn "/" <$> pod.marker of
      Just [name, uid, _] -> Just (name, uid)
      _ -> Nothing
    evidence =
      Evidence
        { bound = isJust binding,
          sameAccount = any (\b -> b.namespace == pod.namespace && b.account == pod.account) binding,
          marked = any (\b -> mark == Just (b.name, b.uid)) binding,
          live = any (not . (.deleting)) binding,
          approved = isJust approval,
          sameTemplate = fmap (.template) approval == fmap (.template) binding,
          rawAllowed = any (\b -> all (`elem` b.rawNetworkContainers) pod.raw) binding,
          current = fmap (.generation) approval == fmap (.generation) binding,
          offered = isJust template,
          implemented = fmap (.generation) template == fmap (.templateGeneration) approval
        }

-- Reads everything anew. A cache that lost its watch cannot admit a Pod.
admit :: Env -> Text -> Text -> Text -> IO (Pod, Grant)
admit env namespace name uid = do
  unless (all valid [namespace, name]) (fail "Invalid Pod name")
  pod <- fetch env ("/api/v1/namespaces/" <> namespace <> "/pods/" <> name) >>= maybe (fail "The Pod does not exist") pure
  unless (pod.uid == uid && pod.node == env.node) (fail "The Pod was replaced or is on another node")
  when pod.deleting (fail "The Pod is terminating")
  let key = namespace <> "." <> pod.account
  binding <- fetch env ("/apis/idr.io/v1/podmeshbindings/" <> key)
  grant <- either (fail . denied) pure (authorize env.settings (maybe Map.empty (Map.singleton key) binding) pod)
  live <- fetch env ("/api/v1/namespaces/" <> namespace) >>= maybe (fail "The namespace does not exist") pure
  unless (Kube.text live ["metadata", "uid"] == grant.binding.namespaceUID) (fail "The binding is for an earlier namespace of this name")
  -- From here on, the absence of either in the caches proves a withdrawal.
  seen <- timeout 10000000 . atomically $ do
    known <- fromMaybe Map.empty <$> readTVar env.pods
    approved <- fromMaybe Map.empty <$> readTVar env.bindings
    check (either (const False) (const True) (maybe (Left (Refused "")) (authorize env.settings approved) (Map.lookup uid known)))
  when (isNothing seen) (fail "Waiting for the API server's changes")
  pure (pod, grant)
  where
    valid part = not (T.null part) && T.length part <= 253 && T.all (\c -> c `elem` ("abcdefghijklmnopqrstuvwxyz0123456789.-" :: String)) part && part `notElem` [".", ".."]

data Standing = Granted Pod Grant | Waiting Pod | Withdrawn (Maybe Pod) | Unknown

standing :: Env -> Text -> STM Standing
standing env uid = do
  pods <- readTVar env.pods
  bindings <- readTVar env.bindings
  held <- readTVar env.attached
  let complete = isJust pods && isJust bindings
      pod = Map.lookup uid =<< pods
      decision = maybe (Left (Revoked "")) (authorize env.settings (fromMaybe Map.empty bindings)) pod
      allowed = Safe.keeps (either Just (const Nothing) decision) && not moved
      -- The spec alone withdraws, without waiting for a new approval.
      moved = or [b.template /= a.record.template | Just p <- [pod], Just b <- [Map.lookup (p.namespace <> "." <> p.account) =<< bindings], a <- Map.elems held, a.record.podUID == uid]
  pure $
    if Safe.withdraw complete allowed
      then Withdrawn pod
      else case (complete, pod, decision) of
        (True, Just p, Right grant) -> Granted p grant
        (True, Just p, _) -> Waiting p
        _ -> Unknown

-- ADD --------------------------------------------------------------------------

add :: Env -> Add -> [Fd] -> IO ()
add env request fds = timed env.metrics "attach" $ do
  netns <- case fds of
    [fd] -> pure fd
    _ -> fail "Expected one network namespace"
  (pod, grant) <- timed env.metrics "authorize" (admit env request.namespace request.podName request.podUID)
  let s = Sandbox request.sandbox pod.uid pod.namespace pod.name grant.binding.template (instanceName grant.policy.shared pod.namespace pod.name)
  repeated <- maybe False (\a -> a.record == s && not a.revoked) . Map.lookup s.sandbox <$> readTVarIO env.attached
  fence env s
  reserve s
  flip finally (atomically (modifyTVar' env.starting (Map.delete s.sandbox))) $
    -- A repeated ADD proves the same namespace again and leaves a working
    -- attachment alone when it fails.
    flip onException (unless repeated (trySync (tell env (Detach s.sandbox)) >> forget env s.sandbox)) $ do
      command 80 (hostSocket env.settings) (Attach s) [netns]
      unless repeated (attach env s [])
      when grant.policy.required $ do
        ready <- timed env.metrics "register" . timeout 60000000 . atomically $ do
          a <- readTVar env.attached >>= maybe (throwSTM (userError "The sandbox was removed")) pure . Map.lookup s.sandbox
          let trusted = if isJust grant.policy.trust then maybe False (null . (.missing)) a.bundle else True
          check (a.registered && isJust a.address && trusted)
        when (isNothing ready) (fail "The mesh did not register the instance in time")
      found <- readTVarIO env.attached
      forM_ (Map.lookup s.sandbox found) (projectViews env pod grant)
  enqueue env [pod.uid]
  where
    reserve s = atomically $ do
      held <- readTVar env.attached
      waiting <- readTVar env.starting
      let used = Set.size (Set.delete s.sandbox (Map.keysSet held <> Map.keysSet waiting))
      when (used >= env.settings.capacity) (throwSTM (userError "The worker's mesh capacity is in use"))
      writeTVar env.starting (Map.insert s.sandbox s.podUID waiting)

-- An earlier sandbox of the Pod keeps neither its address nor its name.
fence :: Env -> Sandbox -> IO ()
fence env s = do
  held <- Map.elems . Map.map (.record) <$> readTVarIO env.attached
  left <- map fst . Map.elems <$> readTVarIO env.unrestored
  let earlier = [r.sandbox | r <- held ++ left, r.podUID == s.podUID, r.sandbox /= s.sandbox]
  forM_ earlier $ \old -> do
    running <- Cri.containers env.cri old
    when (any (.running) running) (fail "Another sandbox of the Pod still runs containers")
    tell env (Detach old)
    atomically (modifyTVar' env.unrestored (Map.delete old))
    forget env old

-- Takes up a sandbox that the helper has attached.
attach :: Env -> Sandbox -> [Fd] -> IO ()
attach env s stored = do
  let wanted = not (null stored) || maybe False (.dns) (Map.lookup s.template env.settings.templates)
  looked <- look env s.sandbox
  now <- getMonotonicTime
  let a = merge now looked (Attached s Nothing Nothing False Nothing Nothing Nothing "unknown" False)
  resolver <- if wanted then Just <$> serveNames env s.sandbox (fromMaybe Dns.emptyView a.view) stored else pure Nothing
  atomically (modifyTVar' env.attached (Map.insert s.sandbox (a :: Attached) {resolver = resolver}))
  noticeMissing env Nothing a
  -- Changes between the first look and the insertion were not assigned to it.
  -- From here on the sandbox counts as taken up, with its descriptors.
  trySync (refresh env [s.sandbox]) >>= either (logLine . describe) pure

serveNames :: Env -> Text -> Dns.View -> [Fd] -> IO Dns.Resolver
serveNames env sandbox view stored = do
  fds <-
    if null stored
      then do
        (reply, fresh) <- callWith 15 (hostSocket env.settings) (Listen sandbox) []
        unless (reply == Null) (fail "Unexpected answer")
        slot <- slotOf env sandbox
        fresh <$ forM_ (zip [0 ..] fresh) (\(i, fd) -> Systemd.storeFdWithName fd (storedName slot i))
      else pure stored
  case fds of
    netns : sockets -> Dns.start env.metrics env.settings.dns.upstreams (dial netns) (closeFd netns) view sockets
    [] -> fail "Incomplete name server sockets"
  where
    dial netns = do
      (reply, fds) <- callWith 15 (hostSocket env.settings) (Connect (any (T.isInfixOf ":") (take 1 env.settings.dns.upstreams))) [netns]
      case (reply :: Value, fds, env.settings.dns.upstreams) of
        (Null, [Fd fd], server : _) -> do
          sock <- mkSocket fd
          flip onException (close sock) $ do
            target <- Dns.numericAddress server
            N.connect sock target
            pure sock
        _ -> mapM_ closeFd fds >> fail "No connection to the cluster's name server"

-- Systemd hands over all names in one variable of at most 128 KiB, so they
-- are numbers, which a file assigns to the sandboxes.
slotOf :: Env -> Text -> IO Int
slotOf env sandbox = withMVar env.saving $ \_ -> do
  known <- readSlots env
  case Map.lookup sandbox known of
    Just slot -> pure slot
    Nothing -> do
      let used = Set.fromList (Map.elems known)
          slot = head' (filter (`Set.notMember` used) [0 ..])
      slot <$ writeSlots env (Map.insert sandbox slot known)
  where
    head' = foldr const 0

readSlots :: Env -> IO (Map Text Int)
readSlots env = fromMaybe Map.empty <$> readSaved 1 (env.stateDirectory </> "sockets.json")

writeSlots :: Env -> Map Text Int -> IO ()
writeSlots env slots = privateFile (env.stateDirectory </> "sockets.json") >>= \f -> write Atomic (Just 0o600) f (encodeState 1 slots)

-- Namespace, listeners and upstream sockets, in the helper's order.
storedName :: Int -> Int -> String
storedName slot i = toEnum (fromEnum 'a' + i) : show slot

forget :: Env -> Text -> IO ()
forget env sandbox = do
  old <- atomically $ do
    held <- readTVar env.attached
    writeTVar env.attached (Map.delete sandbox held)
    pure (Map.lookup sandbox held)
  forM_ (old >>= (.resolver)) Dns.stop
  unstore env sandbox

unstore :: Env -> Text -> IO ()
unstore env sandbox = do
  slots <- readSlots env
  forM_ (Map.lookup sandbox slots) $ \slot -> do
    forM_ [0 .. 4] $ \i -> notify False ("FDSTOREREMOVE=1\nFDNAME=" ++ storedName slot i)
    withMVar env.saving $ \_ -> readSlots env >>= writeSlots env . Map.delete sandbox

-- The records outlive the manager, as do the name servers' sockets in
-- systemd's store, where queries wait while it restarts.
restore :: Env -> [(String, Fd)] -> IO ()
restore env inherited = do
  known <- ask env Records
  slots <- readSlots env
  let owners = Map.fromList [(slot, sandbox) | (sandbox, slot) <- Map.toList slots]
      (stored, partial) = Map.partition (\fds -> all (`Map.member` fds) ['a' .. 'd']) $ Map.fromListWith Map.union [(sandbox, Map.singleton role' fd) | (role' : digits, fd) <- inherited, role' `elem` ['a' .. 'e'], Just slot <- [readMaybe digits], Just sandbox <- [Map.lookup slot owners]]
      recorded = Set.fromList (map (.sandbox) known)
  -- The manager ended while it stored or removed them. A sandbox that is
  -- still recorded gets new ones.
  forM_ (Map.toList partial) $ \(sandbox, fds) -> unstore env sandbox >> mapM_ closeFd fds
  -- A withdrawn Pod has no record, but still resolves names outside the mesh.
  forM_ (Map.toList stored) $ \(sandbox, fds) -> unless (Set.member sandbox recorded) $ do
    resolver <- trySync (serveNames env sandbox Dns.emptyView (Map.elems fds))
    case resolver of
      Left err -> logLine ("Name server of sandbox " ++ T.unpack sandbox ++ ": " ++ describe err)
      Right found -> atomically (modifyTVar' env.attached (Map.insert sandbox (Attached (Sandbox sandbox "" "" "" "" "") Nothing Nothing False Nothing Nothing (Just found) "" True)))
  atomically (writeTVar env.unrestored (Map.fromList [(s.sandbox, (s, maybe [] Map.elems (Map.lookup s.sandbox stored))) | s <- known]))
  adopt env

-- Takes up every recorded sandbox. One that cannot be taken up stays known,
-- so that a withdrawal still reaches it.
adopt :: Env -> IO ()
adopt env = do
  waiting <- readTVarIO env.unrestored
  forM_ waiting $ \(s, fds) -> do
    result <- trySync (attach env s fds)
    case result of
      Right () -> do
        atomically (modifyTVar' env.unrestored (Map.delete s.sandbox))
        enqueue env [s.podUID]
      Left err -> do
        logLine ("Sandbox " ++ T.unpack s.sandbox ++ ": " ++ describe err)
        state <- atomically (standing env s.podUID)
        case state of
          Withdrawn _ -> do
            tell env (Detach s.sandbox)
            mapM_ closeFd fds
            atomically (modifyTVar' env.unrestored (Map.delete s.sandbox))
          _ -> pure ()

-- Mesh state -------------------------------------------------------------------

look :: Env -> Text -> IO Looked
look env sandbox = ask env (View sandbox)

merge :: Double -> Looked -> Attached -> Attached
merge now looked a =
  a
    { view = looked.view >>= decoded . Object,
      address = looked.view >>= \v -> case K.lookup "address" v of Just (String text) -> Just text; _ -> Nothing,
      registered = looked.registered,
      missingSince = if looked.registered then Nothing else a.missingSince <|> Just now,
      bundle = looked.trust
    }

-- Peers keep a registration until its lease runs out, also while the agent
-- restarts and has yet to confirm it again.
graceOf :: Env -> Attached -> Double
graceOf env a = Map.findWithDefault 0 a.record.template env.leases

-- Once a registration has been missing for its lease, the Pod's condition
-- follows without another event.
noticeMissing :: Env -> Maybe Attached -> Attached -> IO ()
noticeMissing env before after =
  when (isJust after.missingSince && maybe True (isNothing . (.missingSince)) before) . void . forkIO $ do
    threadDelay (ceiling (graceOf env after * 1000000) + 100000)
    enqueue env [after.record.podUID]

refresh :: Env -> [Text] -> IO ()
refresh env sandboxes = do
  held <- readTVarIO env.attached
  forM_ [s | s <- sandboxes, maybe True (not . (.revoked)) (Map.lookup s held)] (refreshOne env)

refreshOne :: Env -> Text -> IO ()
refreshOne env sandbox =
  trySync (look env sandbox) >>= \case
    -- The helper has released it.
    Left _ -> do
      known <- ask env Records
      unless (sandbox `elem` map (.sandbox) (known :: [Sandbox])) $ do
        owner <- Map.lookup sandbox <$> readTVarIO env.attached
        unless (maybe True (.revoked) owner) (forget env sandbox)
        forM_ owner (\a -> enqueue env [a.record.podUID])
    Right looked -> do
      now <- getMonotonicTime
      found <- atomically $ do
        held <- readTVar env.attached
        case Map.lookup sandbox held of
          Nothing -> pure Nothing
          Just a -> do
            let next = merge now looked a
            writeTVar env.attached (Map.insert sandbox next held)
            pure (Just (a, next))
      forM_ found $ \(before, a) -> do
        forM_ a.resolver $ \r -> Dns.setView r (fromMaybe Dns.emptyView a.view)
        noticeMissing env (Just before) a
        enqueue env [a.record.podUID]

refreshAll :: Env -> IO ()
refreshAll env = do
  held <- readTVarIO env.attached
  refresh env (Map.keys held)
  states <- readTVarIO env.progress
  enqueue env (Map.keys states)
  let needed = Set.fromList [(a.record.namespace, s.name) | a <- Map.elems held, Just t <- [Map.lookup a.record.template env.settings.templates], Just s <- map (.secret) (Map.elems t.credentials)]
  unused <- atomically $ do
    (keep, drop') <- Map.partitionWithKey (\key _ -> Set.member key needed) <$> readTVar env.secrets
    drop' <$ writeTVar env.secrets keep
  mapM_ (cancel . fst) unused

watchMesh :: Env -> IO ()
watchMesh env = do
  (reply, fds) <- callWith 15 (hostSocket env.settings) Watch []
  case (reply :: Value, fds) of
    (Null, [fd]) -> flip finally (closeFd fd) $ do
      refreshAll env
      fix $ \next -> do
        first <- watchEvents fd
        -- One update replaces several files.
        threadDelay 50000
        held <- readTVarIO env.attached
        let byKey = Map.fromList [(attachmentKey env.settings.unit s, s) | s <- Map.keys held]
            keyOf name = T.take 64 (fromMaybe (T.pack name) (T.stripPrefix "idr-attached-" (T.pack name)))
        when (maybe True (elem (takeFileName env.settings.runtimeFile)) first) $
          ask env Generation >>= atomically . writeTVar env.generation
        -- Without names, a directory can be gone. The caller watches anew.
        forM_ first $ \names -> refresh env (Set.toList (Set.fromList (mapMaybe ((`Map.lookup` byKey) . keyOf) names))) >> next
    _ -> mapM_ closeFd fds >> fail "No mesh watch"

-- A crash between CNI's steps can leave an attachment without a sandbox. Two
-- complete lists a minute apart have to lack it.
orphans :: Env -> IO ()
orphans env = go Set.empty
  where
    go suspects = do
      threadDelay 60000000
      held <- Map.keysSet <$> readTVarIO env.attached
      next <-
        if Set.null held
          then pure Set.empty
          else do
            known <- trySync (Cri.sandboxes env.cri)
            starting <- Map.keysSet <$> readTVarIO env.starting
            let complete = either (const False) (const True) known
                listed = either (const Set.empty) Set.fromList known
                absent = Set.filter (\s -> Safe.orphaned complete (Set.member s listed) (Set.member s starting)) held
            forM_ (Set.intersection suspects absent) $ \s -> do
              logLine ("Releasing the attachment of sandbox " ++ T.unpack s ++ ", which the runtime no longer has")
              tell env (Detach s)
              forget env s
            pure absent
      go next

-- Kubelet ----------------------------------------------------------------------

pluginSockets :: Env -> FilePath -> IO ()
pluginSockets env path = do
  ours <- ask env Generation
  atomically (writeTVar env.generation ours)
  (reply, fds) <- callWith 15 (hostSocket env.settings) Plugins []
  case (reply :: Value) of
    -- A recreated worker has another kubelet directory.
    Null -> race_ (mapConcurrently_ (Csi.join path) fds) (atomically (readTVar env.generation >>= check . (/= ours)))
    _ -> fail "Unexpected answer"

data Role = Address | Trusted | Credential' Text

role :: Text -> Maybe Role
role volume = case volume of
  "idr-mesh" -> Just Address
  "idr-mesh-trust" -> Just Trusted
  _ -> Credential' <$> T.stripPrefix "idr-mesh-" volume

publish :: Env -> Volume -> Map Text Text -> IO ()
publish env v context = timed env.metrics "publish" $ do
  let attribute name = maybe (fail ("Missing volume attribute " ++ T.unpack name)) pure (Map.lookup name context)
  uid <- attribute "csi.storage.k8s.io/pod.uid"
  namespace <- attribute "csi.storage.k8s.io/pod.namespace"
  name <- attribute "csi.storage.k8s.io/pod.name"
  ephemeral <- attribute "csi.storage.k8s.io/ephemeral"
  unless (uid == v.pod && ephemeral == "true") (fail "Not an inline volume of this Pod")
  (pod, grant) <- admit env namespace name uid
  wanted <- maybe (fail "Unknown volume") pure (role v.volume)
  case wanted of
    Address -> unless (Map.lookup "view" context == Just "mesh") (fail "The volume's attributes do not match its name")
    Trusted -> unless (Map.lookup "view" context == Just "trust" && isJust grant.policy.trust && not (null grant.binding.trustContainers)) (fail "The binding grants no trust")
    Credential' c -> unless (Map.lookup "credential" context == Just c && Map.member c grant.binding.credentials) (fail "The binding does not grant this credential")
  -- Kubelet publishes again after its own restart. Files under running
  -- containers then change by rotation only.
  sandbox <- Map.lookup uid . Map.fromListWith (\a _ -> a) . map (\a -> (a.record.podUID, a)) . Map.elems <$> readTVarIO env.attached
  running <- maybe (pure False) (fmap (not . null) . Cri.containers env.cri . (.record.sandbox)) sandbox
  atomically (modifyTVar' env.projected (Map.delete v))
  unless running $ case wanted of
    Credential' c -> do
      policy <- maybe (fail "Unknown credential") pure (Map.lookup c grant.policy.credentials)
      unless (policy.delivery == Projection) (fail "The credential is not projected")
      supply <- supplied env grant.binding.template c policy
      projectCredential env pod c policy supply
    _ -> project env v Map.empty Nothing
  -- A withdrawal that arrived meanwhile applies to these files as well.
  enqueue env [uid]

supplied :: Env -> Text -> Text -> Credential -> IO Supply
supplied env template c policy = do
  found <- Map.lookup (template, c) <$> readTVarIO env.supplies
  case found of
    Just s | s.generation == policy.generation -> pure s
    _ -> fail "The worker does not have the credential's current value yet"

project :: Env -> Volume -> Map Text Bytes -> Maybe Text -> IO ()
project env v files bundle = tell env (Project v files bundle)

projectCredential :: Env -> Pod -> Text -> Credential -> Supply -> IO ()
projectCredential env pod c policy supply = do
  project env (Volume pod.uid ("idr-mesh-" <> c)) (Map.singleton (fromMaybe c policy.file) (Bytes supply.content)) Nothing
  modifyState env pod.uid $ \s -> s {items = Map.alter (Just . advance) c s.items}
  where
    advance old = case old of
      Just item | item.generation == supply.generation -> item
      _ -> changed supply.generation [] old

unpublish :: Env -> Volume -> IO ()
unpublish env v = timed env.metrics "unpublish" $ do
  when (isNothing (role v.volume)) (fail "Unknown volume")
  tell env (Clear v)

projectViews :: Env -> Pod -> Grant -> Attached -> IO ()
projectViews env pod grant a = forM_ pod.volumes $ \case
  FromMesh name | Just wanted <- role name -> case wanted of
    Address -> changing name (project env (Volume pod.uid name) address Nothing)
    Trusted -> changing name . across env grant a trustItem $ do
      -- The answer describes the very bundle that was copied.
      copied <- ask env (Project (Volume pod.uid name) address (Just a.record.sandbox)) :: IO (Maybe Bundle)
      forM_ copied $ \b -> modifyState env pod.uid $ \s -> s {items = Map.alter (Just . advance b) trustItem s.items}
    Credential' _ -> pure ()
  _ -> pure ()
  where
    changing name action = do
      let content = (a.address, (\b -> b.bundle <> " " <> b.generation) <$> a.bundle)
          key = Volume pod.uid name
      known <- Map.lookup key <$> readTVarIO env.projected
      when (known /= Just content) (action >> atomically (modifyTVar' env.projected (Map.insert key content)))
    address = maybe Map.empty (Map.singleton "address" . Bytes . T.encodeUtf8 . (<> "\n")) a.address
    advance b old = case old of
      Just item | item.generation == b.generation && item.certificates == b.certificates -> item
      _ -> changed b.generation b.certificates old

trustItem :: Text
trustItem = "trust"

-- Progress ---------------------------------------------------------------------

stateFile :: Env -> Text -> FilePath
stateFile env uid = env.stateDirectory </> "pods" </> T.unpack uid <.> "json"

loadProgress :: Env -> IO ()
loadProgress env = do
  files <- listIfPresent (env.stateDirectory </> "pods")
  found <- forM files $ \file -> do
    state <- readSaved 1 (env.stateDirectory </> "pods" </> file)
    pure ((,) <$> T.stripSuffix ".json" (T.pack file) <*> fmap afterRestart state)
  atomically (writeTVar env.progress (Map.fromList (catMaybes found)))

modifyState :: Env -> Text -> (PodState -> PodState) -> IO ()
modifyState env uid change = do
  different <- atomically $ do
    states <- readTVar env.progress
    let old = Map.lookup uid states
        next = change (fromMaybe emptyState old)
    (old /= Just next) <$ writeTVar env.progress (Map.insert uid next states)
  -- Writers of one Pod may arrive here in any order. The file gets the latest.
  when different . withMVar env.saving $ \_ -> do
    latest <- Map.lookup uid <$> readTVarIO env.progress
    forM_ latest $ \next -> privateFile (stateFile env uid) >>= \f -> write Atomic (Just 0o600) f (encodeState 1 next)

modifyItem :: Env -> Text -> Text -> (Item -> Item) -> IO ()
modifyItem env uid c change = modifyState env uid (\s -> s {items = Map.adjust change c s.items})

itemOf :: Env -> Text -> Text -> IO (Maybe Item)
itemOf env uid c = (\states -> Map.lookup uid states >>= Map.lookup c . (.items)) <$> readTVarIO env.progress

-- Reconciliation ---------------------------------------------------------------

reconcile :: Env -> Text -> IO ()
reconcile env uid = do
  (state, found) <- atomically ((,) <$> standing env uid <*> (filter ((== uid) . (.record.podUID)) . Map.elems <$> readTVar env.attached))
  case state of
    Unknown -> pure ()
    Withdrawn pod -> do
      forM_ found $ \a -> unless a.revoked $ do
        logLine ("Withdrawing the mesh from Pod " ++ T.unpack (a.record.namespace <> "/" <> a.record.podName))
        tell env (Detach a.record.sandbox)
        atomically (modifyTVar' env.attached (Map.adjust (\x -> (x :: Attached) {revoked = True, registered = False, address = Nothing, view = emptied x.view}) a.record.sandbox))
        forM_ a.resolver $ \r -> Dns.setView r (fromMaybe Dns.emptyView (emptied a.view))
      case pod of
        Nothing -> do
          forM_ found (forget env . (.record.sandbox))
          atomically $ do
            modifyTVar' env.progress (Map.delete uid)
            modifyTVar' env.written (Map.delete uid)
            modifyTVar' env.projected (Map.filterWithKey (\v _ -> v.pod /= uid))
          removeIfExists (stateFile env uid)
        Just p -> do
          forM_ [name | FromMesh name <- p.volumes] (erase p)
          modifyState env uid (\s -> s {items = Map.empty})
          unless (null found) (report env p [("idr.io/pod-mesh", Condition "False" "Revoked" "The binding no longer grants the mesh")])
    Waiting pod -> do
      narrow pod
      forM_ (current found) (\a -> steer env pod a >>= report env pod . pure)
    -- A long drain still follows rotations and withdrawals, as far as the
    -- containers and volumes are there.
    Granted pod grant | pod.deleting -> do
      narrow pod
      forM_ (current found) $ \a -> do
        steer env pod a >>= report env pod . pure
        trySync (rotate env pod grant a) >>= either (logLine . (("Terminating Pod " ++ T.unpack pod.name ++ ": ") ++) . describe) pure
    Granted pod grant ->
      narrow pod
        >> forM_
          (current found)
          ( \a -> do
              modifyState env uid $ \s ->
                if s.sandbox == a.record.sandbox
                  then PodState s.sandbox (maybe a.address Just s.address) s.items
                  else PodState a.record.sandbox a.address s.items
              projectViews env pod grant a
              rotate env pod grant a
              gate <- steer env pod a
              state <- describeState env pod grant a
              report env pod [gate, state]
          )
  where
    erase pod name = do
      project env (Volume pod.uid name) Map.empty Nothing
      atomically (modifyTVar' env.projected (Map.delete (Volume pod.uid name)))
    -- A volume is one directory for all its containers. If one of them lost
    -- the credential, none keeps it.
    narrow pod = do
      bindings <- fromMaybe Map.empty <$> readTVarIO env.bindings
      states <- readTVarIO env.progress
      forM_ (effective <$> Map.lookup (pod.namespace <> "." <> pod.account) bindings) $ \b ->
        forM_ [(name, c) | FromMesh name <- pod.volumes, Just (Credential' c) <- [role name], c `elem` maybe [] (Map.keys . (.items)) (Map.lookup pod.uid states)] $ \(name, c) -> do
          let readers = Map.findWithDefault [] name pod.mounts
          unless (all (`elem` Map.findWithDefault [] c b.credentials) readers && Map.member c b.credentials) $ do
            logLine ("Withdrawing credential " ++ T.unpack c ++ " from Pod " ++ T.unpack (pod.namespace <> "/" <> pod.name))
            erase pod name
            modifyState env uid (\s -> s {items = Map.delete c s.items})
    current found = listToMaybe [a | a <- found, not a.revoked]
    emptied = fmap (\v -> (v :: Dns.View) {Dns.peers = [], Dns.ownAddress = Nothing})

-- Readiness in the mesh follows the containers, never the Pod's overall
-- readiness, which waits for this very condition.
steer :: Env -> Pod -> Attached -> IO (Text, Condition)
steer env pod a = do
  failed <- outOfService env a
  now <- getMonotonicTime
  let holds name = maybe False ((== "True") . (.status)) (Map.lookup name pod.conditions)
      others = filter (/= "idr.io/pod-mesh") pod.gates
      wanted
        | pod.deleting = "draining"
        | holds "ContainersReady" && all holds others && not failed = "ready"
        | otherwise = "unready"
      -- A Pod in service stays so while peers may still hold its
      -- registration, also across a restart of this manager.
      kept = holds "idr.io/pod-mesh" && maybe False (\since -> now - since < graceOf env a) a.missingSince
      up = (a.registered || kept) && isJust a.address
  when (a.readiness /= wanted) $ do
    tell env (Readiness a.record.sandbox wanted)
    atomically (modifyTVar' env.attached (Map.adjust (\x -> (x :: Attached) {readiness = wanted}) a.record.sandbox))
  pure . ("idr.io/pod-mesh",) $ case () of
    _
      | pod.deleting -> Condition "False" "Draining" ""
      | not up -> Condition "False" "Unregistered" "The mesh has not registered the Pod"
      | failed -> Condition "False" "Credential" "A credential was not accepted"
      | otherwise -> Condition "True" "Ready" ""

report :: Env -> Pod -> [(Text, Condition)] -> IO ()
report env pod wanted = do
  earlier <- Map.findWithDefault Map.empty pod.uid <$> readTVarIO env.written
  let different = [(kind, c) | (kind, c) <- wanted, Map.lookup kind pod.conditions /= Just c, Map.lookup kind earlier /= Just c || isJust (Map.lookup kind pod.conditions)]
  unless (null different) $ do
    now <- getCurrentTime
    let body (kind, c) =
          object $
            ["type" .= kind, "status" .= c.status, "reason" .= c.reason, "message" .= c.message]
              ++ ["lastTransitionTime" .= T.pack (iso now) | fmap (.status) (Map.lookup kind pod.conditions) /= Just c.status]
    done <- patched env ("/api/v1/namespaces/" <> pod.namespace <> "/pods/" <> pod.name <> "/status") (object ["metadata" .= object ["uid" .= pod.uid], "status" .= object ["conditions" .= map body different]])
    when done (atomically (modifyTVar' env.written (Map.insertWith Map.union pod.uid (Map.fromList different))))
  where
    iso now = take 19 (map (\c -> if c == ' ' then 'T' else c) (show now)) ++ "Z"

-- Rotation ---------------------------------------------------------------------

readers :: Grant -> Text -> [Text]
readers grant c
  | c == trustItem = grant.binding.trustContainers
  | otherwise = Map.findWithDefault [] c grant.binding.credentials

-- Asks the runtime itself around a change of the files. The API server hears
-- of a restarted container later.
across :: Env -> Grant -> Attached -> Text -> IO () -> IO ()
across env grant a c change = do
  let uid = a.record.podUID
      live = (\found -> [(x.ident, x.name) | x <- found, x.name `elem` readers grant c]) <$> Cri.containers env.cri a.record.sandbox
  before <- live
  modifyItem env uid c (observe before)
  earlier <- itemOf env uid c
  change
  after <- live
  modifyItem env uid c (observeAcross earlier after)

-- Whether a credential failed whose policy takes the Pod out of service.
outOfService :: Env -> Attached -> IO Bool
outOfService env a = do
  state <- Map.lookup a.record.podUID <$> readTVarIO env.progress
  let template = Map.lookup a.record.template env.settings.templates
      policies = maybe Map.empty (Map.map (.reload) . (.credentials)) template <> maybe Map.empty (maybe Map.empty (Map.singleton trustItem . (.reload)) . (.trust)) template
      strict c = maybe False ((== Unready) . (.onFailure)) (Map.lookup c policies)
  pure (or [summary False item == "Failed" | (c, item) <- maybe [] (Map.toList . (.items)) state, strict c])

rotate :: Env -> Pod -> Grant -> Attached -> IO ()
rotate env pod grant a = do
  observed <- observeContainers
  forM_ (Map.toList (Map.intersectionWith (,) grant.policy.credentials grant.binding.credentials)) $ \(c, (policy, _)) -> do
    let turn = Map.lookup c grant.binding.rotations
    available <- case policy.delivery of
      Projection -> fmap (.generation) . Map.lookup (grant.binding.template, c) <$> readTVarIO env.supplies
      Secret -> fmap (.version) <$> secretVersion env pod policy
    item <- itemOf env pod.uid c
    let mine = permitted pod.uid policy.reload turn available
    case (policy.delivery, available) of
      (Projection, Just new)
        | new == policy.generation,
          Just old <- item,
          old.generation /= new,
          policy.onChange /= Reload || mine -> do
            supply <- supplied env grant.binding.template c policy
            across env grant a c (projectCredential env pod c policy supply)
      -- Without the key or the mount there is nothing to wait for. A change
      -- of either comes back here.
      (Secret, Just new)
        | fmap (.generation) item /= Just new,
          Just wanted <- policy.secret,
          not (null (secretPaths wanted pod)) -> do
            value <- secretVersion env pod policy
            when (maybe False (Map.member wanted.key . (.values)) value) (awaitMounted env pod grant a c policy new)
      _ -> pure ()
    when (policy.onChange == Reload) $ do
      forM_ turn (retryWith c)
      deliver env pod c policy.reload mine
      recheck env pod c policy.reload
  trust observed
  where
    -- A new attempt starts over after a failure.
    retryWith c t = modifyItem env pod.uid c $ \i ->
      if i.attempt /= t.attempt then i {attempt = t.attempt, containers = Map.map (\s -> case s.result of Just (_, Failed) -> s {result = Nothing, signalled = Nothing}; _ -> s) i.containers} else i
    observeContainers = do
      state <- Map.lookup pod.uid <$> readTVarIO env.progress
      let items = maybe Map.empty (.items) state
          unseen = or [Map.notMember ident item.containers | (c, item) <- Map.toList items, (name, ident) <- Map.toList pod.running, name `elem` readers grant c]
          vanished = or [ident `notElem` Map.elems pod.running | item <- Map.elems items, ident <- Map.keys item.containers]
      when (unseen || vanished || any (Map.null . (.containers)) items) $ do
        live <- Cri.containers env.cri a.record.sandbox
        modifyState env pod.uid $ \s -> s {items = Map.mapWithKey (\c -> observe [(x.ident, x.name) | x <- live, x.name `elem` readers grant c]) s.items}
    trust () = forM_ ((,) <$> grant.policy.trust <*> a.bundle) $ \(policy, b) -> do
      when (policy.onChange == Reload) $ do
        let turn = Map.lookup trustItem grant.binding.rotations
        forM_ turn (retryWith trustItem)
        deliver env pod trustItem policy.reload (permitted pod.uid policy.reload turn (Just (fingerprint b.certificates)))
        recheck env pod trustItem policy.reload
      item <- itemOf env pod.uid trustItem
      let current = maybe False ((== b.generation) . (.generation)) item
          done i = policy.onChange == Reread || all (\c -> settled i c) (Map.elems i.containers)
          wanted = not (null grant.binding.trustContainers)
      when (not b.adopted && null b.missing && (not wanted || (current && maybe False done item))) $
        tell env (Adopt a.record.sandbox b.generation)

permitted :: Text -> ReloadPolicy -> Maybe Rotation -> Maybe Text -> Bool
permitted uid policy turn available
  | not policy.coordinated = True
  | otherwise = False `fromMaybe` fmap allowed turn
  where
    allowed (t :: Rotation) = t.phase == "Independent" || (Just t.generation == available && t.turn == Just uid)

-- System certificates do not count.
fingerprint :: [Text] -> Text
fingerprint certificates = T.take 32 (digest (T.encodeUtf8 (T.intercalate "," certificates)))

secretVersion :: Env -> Pod -> Credential -> IO (Maybe SecretVersion)
secretVersion env pod policy = case policy.secret of
  Nothing -> pure Nothing
  Just wanted -> do
    let key = (pod.namespace, wanted.name)
    known <- Map.lookup key <$> readTVarIO env.secrets
    case known of
      Just (_, value) -> readTVarIO value
      Nothing -> do
        value <- newTVarIO Nothing
        follower <- async . Kube.follow env.client ("/api/v1/namespaces/" <> pod.namespace <> "/secrets") [("fieldSelector", "metadata.name=" <> wanted.name)] $ \change -> do
          let next = case change of
                Listed found -> Just (listToMaybe found >>= decoded)
                Put found -> Just (decoded found)
                Gone _ -> Just Nothing
                Alive -> Nothing
          forM_ next $ \v -> do
            different <- atomically $ do
              old <- readTVar value
              writeTVar value v
              pure (old /= v)
            when different (atomically (heldPods env) >>= enqueue env)
        raced <- atomically $ do
          all' <- readTVar env.secrets
          if Map.member key all' then pure True else False <$ writeTVar env.secrets (Map.insert key (follower, value) all')
        when raced (cancel follower)
        pure Nothing

-- One task per Pod and item beside the reconciliation.
once :: Env -> Text -> Text -> IO () -> IO ()
once env uid c action = do
  mine <- atomically $ do
    running <- readTVar env.tasks
    if Set.member (uid, c) running then pure False else True <$ writeTVar env.tasks (Set.insert (uid, c) running)
  when mine . void $ forkFinally action $ \result -> do
    atomically (modifyTVar' env.tasks (Set.delete (uid, c)))
    either (logLine . (("Rotation of " ++ T.unpack c ++ " in Pod " ++ T.unpack uid ++ ": ") ++) . describe) pure result
    when (either (const True) (const False) result) (threadDelay 5000000)
    enqueue env [uid]

-- Kubelet decides when a mounted Secret changes. Its files count as changed
-- once they hold the value that the API server has.
awaitMounted :: Env -> Pod -> Grant -> Attached -> Text -> Credential -> Text -> IO ()
awaitMounted env pod grant a c policy new = once env pod.uid ("mounted " <> c) $ do
  value <- secretVersion env pod policy
  let places = maybe [] (`secretPaths` pod) policy.secret
      wanted = do
        v <- value
        s <- policy.secret
        if v.version == new then digest <$> Map.lookup s.key v.values else Nothing
      mounted (v, path) = (Mounted pod.uid v.plugin v.volume, path)
  case (wanted, places) of
    (Just expected, _ : _) -> do
      (reply, fds) <- callWith 15 (hostSocket env.settings) (WatchMounted (fst (mounted (head' places)))) []
      flip finally (mapM_ closeFd fds) $ case (reply :: Value, fds) of
        (Null, [fd]) -> do
          let arrived = and <$> mapM (\p -> (== Just expected) <$> ask env (uncurry ReadMounted (mounted p))) places
              loop tries = do
                done <- arrived
                -- After another change, kubelet may never mount this one.
                current <- fmap (.version) <$> secretVersion env pod policy
                unless (done || current /= Just new || tries <= (0 :: Int)) (timeout 30000000 (watchEvents fd) >> loop (tries - 1))
          loop 20
          done <- arrived
          when done (across env grant a c (modifyState env pod.uid (\s -> s {items = Map.alter (Just . changed new []) c s.items})))
        _ -> fail "No Secret watch"
    _ -> pure ()
  where
    head' = \case
      x : _ -> x
      [] -> error "no Secret volume"

-- A failed check may succeed later, for example after a service that the
-- application needs came back. That also resumes a paused rollout.
recheck :: Env -> Pod -> Text -> ReloadPolicy -> IO ()
recheck env pod c policy = do
  item <- itemOf env pod.uid c
  let failed = [ident | i <- maybe [] pure item, (ident, s) <- Map.toList i.containers, outcome i s == Just Failed]
  unless (null failed || null policy.check) . once env pod.uid ("again " <> c) $ do
    threadDelay 60000000
    forM_ failed $ \ident -> do
      before <- itemOf env pod.uid c
      passed <- either (const False) id <$> trySync (Cri.execute env.cri ident policy.check 30)
      modifyItem env pod.uid c $ \i ->
        let same = fmap (.epoch) before == Just i.epoch
            -- Meanwhile a new attempt may have to signal the container first.
            stillFailed = (Map.lookup ident i.containers >>= outcome i) == Just Failed
         in if Safe.accept stillFailed same passed
              then i {containers = Map.adjust (\s -> s {result = Just (i.epoch, Verified), trusted = i.certificates}) ident i.containers}
              else i

-- Signals the containers that run with earlier files and waits for their
-- check. Every step looks again at whether it still concerns them.
deliver :: Env -> Pod -> Text -> ReloadPolicy -> Bool -> IO ()
deliver env pod c policy mine = do
  item <- itemOf env pod.uid c
  let pending i = [ident | (ident, s) <- Map.toList i.containers, not (settled i s), isNothing (outcome i s), mine || s.signalled == Just i.epoch]
  forM_ item $ \i -> unless (null (pending i)) . once env pod.uid c $
    bracket_ (atomically (readTVar env.permits >>= \n -> check (n > 0) >> writeTVar env.permits (n - 1))) (atomically (modifyTVar' env.permits (+ 1))) $
      timed env.metrics "reload" $ do
        latest <- itemOf env pod.uid c
        forM_ latest $ \now -> forM_ (pending now) $ \ident ->
          -- The next attempt starts from the recorded signal.
          one now.epoch now.certificates ident `onException` modifyItem env pod.uid c (\x -> x {containers = Map.adjust (\s -> s {result = Nothing}) ident x.containers})
  where
    still epoch ident = do
      item <- itemOf env pod.uid c
      pure (maybe False (\i -> i.epoch == epoch) item, maybe False (Map.member ident . (.containers)) item)
    record epoch ident found = modifyItem env pod.uid c $ \i ->
      if i.epoch /= epoch then i else i {containers = Map.adjust (\s -> s {result = Just (epoch, found)}) ident i.containers}
    one epoch certificates ident = do
      item <- itemOf env pod.uid c
      let before = item >>= Map.lookup ident . (.containers)
          sent = maybe False ((== Just epoch) . (.signalled)) before
      same <- fst <$> still epoch ident
      record epoch ident Running
      when (Safe.signal same mine sent) $ do
        arrived <- Cri.signal env.cri ident (fromIntegral policy.signal)
        count env.metrics "signals_total" [("result", if arrived then "sent" else "gone")]
        modifyItem env pod.uid c $ \i ->
          if arrived
            then i {containers = Map.adjust (\s -> s {signalled = Just epoch}) ident i.containers}
            else i {containers = Map.delete ident i.containers}
      present <- still epoch ident
      when (present == (True, True)) $
        if null policy.check
          then record epoch ident Notified
          else do
            end <- (+ fromIntegral policy.timeoutSeconds) <$> getMonotonicTime
            verify epoch certificates ident end (1 :: Int)
    verify epoch certificates ident end delay = do
      now <- getMonotonicTime
      let left = ceiling (end - now) :: Int
      passed <- if left <= 0 then pure False else either (const False) id <$> trySync (Cri.execute env.cri ident policy.check (min 30 left))
      (sameGeneration, sameContainer) <- still epoch ident
      if Safe.accept sameContainer sameGeneration passed
        then do
          modifyItem env pod.uid c $ \i -> i {containers = Map.adjust (\s -> s {trusted = certificates}) ident i.containers}
          record epoch ident Verified
        else when (sameContainer && sameGeneration) $ do
          later <- getMonotonicTime
          if later >= end
            then do
              record epoch ident Failed
              count env.metrics "reload_failures_total" [("item", c)]
              logLine ("Pod " ++ T.unpack (pod.namespace <> "/" <> pod.name) ++ " did not confirm " ++ T.unpack c ++ " within " ++ show policy.timeoutSeconds ++ " seconds")
            else threadDelay (delay * 1000000) >> verify epoch certificates ident end (min 5 (delay * 2))

describeState :: Env -> Pod -> Grant -> Attached -> IO (Text, Condition)
describeState env pod grant a = do
  state <- Map.findWithDefault emptyState pod.uid <$> readTVarIO env.progress
  supplies <- readTVarIO env.supplies
  versions <- fmap Map.fromList . forM (Map.toList grant.policy.credentials) $ \(c, policy) ->
    (c,) <$> case policy.delivery of
      Projection -> pure ((.generation) <$> Map.lookup (grant.binding.template, c) supplies)
      Secret -> fmap (.version) <$> secretVersion env pod policy
  let describe' c item =
        let bundled = c == trustItem
            newest = if bundled then fingerprint item.certificates else fromMaybe item.generation (Map.findWithDefault Nothing c versions)
            projected = if bundled then newest else item.generation
            unsettled = [s | s <- Map.elems item.containers, not (settled item s)]
            held = [s | s <- if null unsettled then Map.elems item.containers else unsettled]
            started = case listToMaybe held of
              Just s | not bundled -> s.started
              -- Differs even if the bundle came back to earlier content.
              Just s | not (null unsettled) -> fingerprint s.trusted <> "-"
              _ -> newest
            result
              | newest /= projected = "Waiting"
              | not bundled, reloads c = summary False item
              | bundled, null unsettled = "Current"
              | bundled, fmap (.onChange) grant.policy.trust == Just Replace = "Notified"
              | bundled = summary False item
              | null unsettled = "Current"
              | otherwise = "Notified"
         in object
              [ "started" .= started,
                "available" .= newest,
                "projected" .= projected,
                "container" .= fromMaybe "" (listToMaybe (Map.keys (Map.filter (`elem` held) item.containers))),
                "attempt" .= item.attempt,
                "result" .= (result :: Text)
              ]
      reloads c = maybe False ((== Reload) . (.onChange)) (Map.lookup c grant.policy.credentials)
      body =
        object
          [ "version" .= (1 :: Int),
            "binding" .= grant.binding.uid,
            "revision" .= maybe "" (last . T.splitOn "/") pod.marker,
            "sandbox" .= a.record.sandbox,
            "address" .= a.address,
            "addressChanged" .= (isJust a.address && isJust state.address && a.address /= state.address),
            "credentials" .= Map.mapWithKey describe' state.items
          ]
  pure ("idr.io/pod-mesh-state", Condition "True" "Reported" (T.decodeUtf8 (BL.toStrict (encode body))))

-- Credentials ------------------------------------------------------------------

supplyDirectory :: Env -> Text -> Text -> FilePath
supplyDirectory env template c = env.stateDirectory </> "credentials" </> T.unpack template <> "." <> T.unpack c

loadSupplies :: Env -> IO ()
loadSupplies env = do
  found <- forM [(t, c, policy) | (t, template) <- Map.toList env.settings.templates, (c, policy) <- Map.toList template.credentials, policy.delivery == Projection] $ \(t, c, _) -> do
    generation <- readOptionalFile (supplyDirectory env t c </> "generation")
    content <- readOptionalFile (supplyDirectory env t c </> "value")
    pure (((t, c),) <$> (Supplied . T.decodeUtf8 <$> generation <*> content))
  let current = Map.fromList (catMaybes found)
  atomically (writeTVar env.supplies current)
  -- Credentials that left the configuration leave the disk.
  files <- listIfPresent (env.stateDirectory </> "credentials")
  let wanted = [T.unpack t <> "." <> T.unpack c | (t, template) <- Map.toList env.settings.templates, c <- Map.keys template.credentials]
  forM_ files $ \file -> unless (file `elem` wanted) (removePathForcibly (env.stateDirectory </> "credentials" </> file))

controlled :: Env -> Control -> IO Value
controlled env = \case
  Supply t c generation (Bytes value) -> do
    let directory = supplyDirectory env t c
        put name bytes = privateFile (directory </> name) >>= \f -> write Atomic (Just 0o600) f bytes
    unless (isJust (Map.lookup t env.settings.templates >>= Map.lookup c . (.credentials))) (fail "Unknown credential")
    createDirectoryIfMissing True directory
    -- A crash in between leaves no generation, and so no supply.
    removeIfExists (directory </> "generation")
    put "value" value
    put "generation" (T.encodeUtf8 generation)
    atomically (modifyTVar' env.supplies (Map.insert (t, c) (Supplied generation value)))
    states <- readTVarIO env.progress
    Null <$ enqueue env (Map.keys states)
  Settle seconds -> settle env seconds
  Certify t generation -> certify env t generation

-- Waits for the reloads that this worker makes on its own. The controller
-- waits for those that take turns.
settle :: Env -> Int -> IO Value
settle env seconds = do
  registerDelay (seconds * 1000000) >>= \late -> do
    outcome' <- atomically $ do
      over <- readTVar late
      pending <- affected
      let failures = [who | (who, "Failed") <- pending]
          waiting = [who | (who, result) <- pending, result `elem` ["Waiting", "Running"]]
          -- The cluster's part of the deployment may still be on its way.
          unapproved = [who | (who, "Unapproved") <- pending]
      if not (null failures)
        then pure (Left ("Pods did not accept a credential: " <> T.intercalate ", " failures))
        else case () of
          _
            | null waiting && (over || null unapproved) -> pure (Right unapproved)
            | over -> pure (Left ("Pods still wait for a credential: " <> T.intercalate ", " waiting))
            | otherwise -> retry
    case outcome' of
      Left why -> fail (T.unpack why)
      Right unapproved -> do
        unless (null unapproved) (logLine ("Credentials follow once the binding is approved for this worker's template: " ++ T.unpack (T.intercalate ", " unapproved)))
        pure Null
  where
    affected = do
      listedPods <- readTVar env.pods
      listedBindings <- readTVar env.bindings
      held <- Map.filter (not . (.revoked)) <$> readTVar env.attached
      left <- Map.filter ((`Map.member` env.settings.templates) . (.template) . fst) <$> readTVar env.unrestored
      states <- readTVar env.progress
      supplies <- readTVar env.supplies
      -- The same deployment may have restarted this process. Until it has
      -- both lists, it cannot tell that a Pod needs nothing.
      let unjudged = map fst (Map.elems left) ++ (if isJust listedPods && isJust listedBindings then [] else map (.record) (Map.elems held))
          pods = fromMaybe Map.empty listedPods
          bindings = fromMaybe Map.empty listedBindings
          live = [(pod, decision) | a <- Map.elems held, Just pod <- [Map.lookup a.record.podUID pods], not pod.deleting, let decision = authorize env.settings bindings pod]
      pure $
        [(s.namespace <> "/" <> s.podName, "Waiting") | s <- unjudged]
          ++ [(pod.namespace <> "/" <> pod.name, "Unapproved") | (pod, Left (Refused _)) <- live]
          ++ [ (pod.namespace <> "/" <> pod.name <> " (" <> c <> ")", if fmap (.generation) (Map.lookup (grant.binding.template, c) supplies) /= Just item.generation then "Waiting" else summary False item)
             | (pod, Right grant) <- live,
               (c, policy) <- Map.toList grant.policy.credentials,
               policy.delivery == Projection,
               policy.onChange == Reload,
               not policy.reload.coordinated,
               Just item <- [Map.lookup pod.uid states >>= Map.lookup c . (.items)]
             ]

-- Whether a Pod of this template would start here now.
-- The answer names what is missing.
certify :: Env -> Text -> Text -> IO Value
certify env t generation = do
  chain <- ask env Chained
  (synced, plugin, supplies) <- atomically ((,,) <$> ((&&) <$> (isJust <$> readTVar env.pods) <*> (isJust <$> readTVar env.bindings)) <*> readTVar env.plugin <*> readTVar env.supplies)
  let template = Map.lookup t env.settings.templates
      lacking = ["credential " <> c | tpl <- maybe [] pure template, (c, policy) <- Map.toList tpl.credentials, policy.delivery == Projection, fmap (.generation) (Map.lookup (t, c) supplies) /= Just policy.generation]
      waiting = ["CNI chain" | not chain] ++ ["API watches" | not synced] ++ ["kubelet registration" | not plugin] ++ lacking
  pure $ case template of
    Just found | found.generation == generation -> toJSON (waiting :: [Text])
    _ -> Null

exportMetrics :: Env -> FilePath -> IO ()
exportMetrics env path = do
  held <- Map.elems <$> readTVarIO env.attached
  waiting <- Set.size <$> readTVarIO env.queue
  gauge env.metrics "attachments" [] (fromIntegral (length held))
  gauge env.metrics "attachments_unregistered" [] (fromIntegral (length [() | a <- held, not a.registered, not a.revoked]))
  gauge env.metrics "attachments_revoked" [] (fromIntegral (length [() | a <- held, a.revoked]))
  gauge env.metrics "capacity" [] (fromIntegral env.settings.capacity)
  now <- getMonotonicTime
  heard <- readTVarIO env.heard
  forM_ ["pods", "bindings"] $ \resource ->
    gauge env.metrics "watch_silence_seconds" [("resource", resource)] (now - Map.findWithDefault 0 resource heard)
  states <- readTVarIO env.progress
  let templates = Map.fromList [(a.record.podUID, t) | a <- held, Just t <- [Map.lookup a.record.template env.settings.templates]]
      onChangeOf uid c = Map.lookup uid templates >>= \t -> if c == trustItem then (.onChange) <$> t.trust else (.onChange) <$> Map.lookup c t.credentials
      -- Such an application reads the new file by itself, and nothing tells when.
      unattended uid c = onChangeOf uid c `elem` [Just None, Just Reread]
      results = [if unattended uid c then "Current" else summary False item | (uid, s) <- Map.toList states, (c, item) <- Map.toList s.items]
  forM_ ["Current", "Waiting", "Running", "Notified", "Verified", "Failed"] $ \result ->
    gauge env.metrics "credentials" [("result", T.toLower result)] (fromIntegral (length (filter (== result) results)))
  gauge env.metrics "queue" [] (fromIntegral waiting)
  text <- render [("worker", env.settings.unit)] env.metrics
  privateFile path >>= \f -> write Atomic (Just 0o644) f (T.encodeUtf8 text)
