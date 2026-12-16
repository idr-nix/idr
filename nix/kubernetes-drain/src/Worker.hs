{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

module Worker (worker) where

import API qualified
import Control.Applicative ((<|>))
import Control.Concurrent (newMVar, newQSem, signalQSem, threadDelay, waitQSem, withMVar)
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (SomeException, bracket, bracket_, catch, displayException, finally, onException, throwIO)
import Control.Monad (filterM, foldM, forM, forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit, isHexDigit, isSpace)
import Data.Either (partitionEithers)
import Data.IORef
import Data.List (find, intercalate, isPrefixOf, nub, sort, uncons)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe)
import Data.Semigroup (sconcat)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Generics (Generic)
import IDR.Common.File qualified as F
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (callChild, readChild, tryChild)
import IDR.Common.State qualified as State
import Lock (Stage (..))
import Lock qualified
import MAlonzo.Code.Recovery qualified as Recovery
import Metrics (publishFile)
import Network.Socket qualified as N
import Protocol
import Shutdown qualified
import System.Directory
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitSuccess, exitWith)
import System.FileLock (SharedExclusive (Exclusive), tryLockFile, unlockFile, withFileLock)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isUserError)
import System.Process (rawSystem)
import System.Timeout (timeout)
import Text.Read (readMaybe)
import Transport qualified

data Inventory = Inventory {version :: Int, workers :: [Worker], retire :: Map.Map String [Text], preDrainChecks :: [NonEmpty String], postRecoveryUnits, postRecoveryWaits :: [String]} deriving (Generic, FromJSON)

data Identity = Identity {version :: Int, nodeName :: Text, nodeIPs :: [Text]} deriving (Generic, FromJSON)

-- The kubelet that a bundle selects. The paths are those outside the store
-- that it needs from the running system. Its units start no kubelet with more
-- Pods than their slots, or whose budget lacks a reservation that they
-- require. Without a budget, maxPods is known here.
data Kubelet = Kubelet
  { version :: Int,
    kubernetes :: Text,
    paths :: [FilePath],
    maxPods, podSlots :: Maybe Int,
    reservations :: Maybe [Text]
  }
  deriving (Generic, FromJSON)

-- Parts of the description that a worker publishes of its running runtime.
data Runtime = Runtime {version :: Int, unit, node, isolation :: Text, init :: Maybe Init} deriving (Generic, FromJSON)

data Init = Init {pid, startTime :: Integer} deriving (Generic, FromJSON)

-- One cluster's turn: its ticket, and the bundles that its workers here had
-- selected before it.
data Part = Part {ticket :: Ticket, prior :: NonEmpty (String, Maybe FilePath)} deriving (Eq, Generic, FromJSON, ToJSON)

-- The turns of the clusters of a group, taken in the order of the cluster
-- names, so that machines waiting for each other's clusters cannot hold
-- each other up. A reboot's turn is not bound to a generation: the workers
-- return on whichever boots. Nor is a turn to stage volumes again. While the
-- workers of some clusters return after a shutdown, the parts of the others
-- stay away, closed.
data Journal = Journal {parts :: NonEmpty Part, away :: [Part], previous, target :: FilePath, coupled, reboot :: Bool, stage :: Stage} deriving (Eq, Generic, FromJSON, ToJSON)

priors :: Journal -> [(String, Maybe FilePath)]
priors j = concatMap (NE.toList . (.prior)) (NE.toList j.parts ++ j.away)

stageOf :: Worker -> Journal -> Stage
stageOf w j = if any (any ((== w.name) . fst) . (.prior)) j.away then Closed else j.stage

clusterOf :: Part -> Text
clusterOf p = (NE.head p.ticket.bindings).cluster

-- The workers of each part, in the order of its ticket.
partsOf :: NonEmpty Worker -> Journal -> IO (NonEmpty (NonEmpty Worker, Ticket))
partsOf group j = forM j.parts $ \p -> do
  ws <- forM p.prior $ \(name, _) -> maybe (fail "Worker membership changed during maintenance") pure (find ((== name) . (.name)) group)
  pure (ws, p.ticket)

onGeneration :: FilePath -> Journal -> Journal
onGeneration live j = if j.reboot || restaging j then j {previous = live, target = live} else j

-- The generation whose bundles an opening turn has selected. A turn to stage
-- volumes again selects none.
openedOn :: FilePath -> Journal -> FilePath
openedOn live j = if restaging j then live else j.target

restaging :: Journal -> Bool
restaging j = any (isJust . (.ticket.volumes)) j.parts

-- Whether the worker drained at a shutdown and has not returned since.
absent :: Worker -> Journal -> Bool
absent w j = j.reboot && stageOf w j == Closed

-- The part of only the workers that are chosen by name.
shareOf :: (String -> Bool) -> Part -> Maybe Part
shareOf chosen (Part t prior) = do
  kept <- NE.nonEmpty (NE.filter (chosen . fst . snd) (NE.zip t.bindings prior))
  pure (Part (Ticket (fmap fst kept) t.operation t.revision t.volumes) (fmap snd kept))

-- The workers of each cluster, in the order of the cluster names.
clusters :: NonEmpty Worker -> IO (NonEmpty (NonEmpty Worker))
clusters group = fmap (fmap snd) . NE.groupAllWith1 fst <$> forM group (\w -> (\b -> (b.cluster, w)) <$> binding w)

current, state, roots, guards :: FilePath
current = "/run/current-system"
state = "/var/lib/idr-kubernetes-drain"
roots = "/nix/var/nix/gcroots/idr-kubernetes-drain"
guards = "etc/idr-service-drain.json"

inventoryOf :: FilePath -> IO Inventory
inventoryOf system = do
  found <- F.optionalFile (load @Inventory (system </> "etc/idr-kubernetes-drain.json"))
  forM_ found $ \i -> check (i.version == 1) "Unknown worker inventory"
  pure (fromMaybe (Inventory 1 [] Map.empty [] [] []) found)

members :: FilePath -> IO [Worker]
members system = (.workers) <$> inventoryOf system

-- Node names are unique only within a cluster. The service name also
-- identifies the outgoing worker when the target no longer runs it.
listed :: Inventory -> Worker -> IO Bool
listed inventory w = case Map.lookup w.name inventory.retire of
  Nothing -> pure False
  Just names -> maybe False (`elem` names) <$> nodeOf w

-- The binding keeps the Node name across boots, also while the node service
-- cannot publish the identity, as when the registrar refuses the worker.
nodeOf :: Worker -> IO (Maybe Text)
nodeOf w = do
  identity <- F.optionalFile (load @Identity w.identityFile)
  bound <- if isJust identity || null w.bindingFile then pure Nothing else F.optionalFile (load @Binding w.bindingFile)
  pure (fmap (.nodeName) identity <|> fmap (.nodeName) bound)

isRetired :: Worker -> IO Bool
isRetired w = (== Just True) <$> saved @Bool w "retired"

local :: String -> IO Worker
local name = members current >>= maybe (fail ("Unknown worker " ++ name)) pure . find ((== name) . (.name))

path :: Worker -> String -> FilePath
path w kind = state </> (w.name ++ "." ++ kind)

save :: (ToJSON a) => Worker -> String -> a -> IO ()
save w kind = writeState (path w kind)

writeState :: (ToJSON a) => FilePath -> a -> IO ()
writeState dest value = do
  file <- F.privateFile dest
  F.write F.Durable (Just 0o600) file (State.encodeState 1 value)

saved :: (FromJSON a) => Worker -> String -> IO (Maybe a)
saved w kind = readState (path w kind)

readState :: (FromJSON a) => FilePath -> IO (Maybe a)
readState kind =
  State.readHeld 1 parseJSON kind >>= \case
    State.Absent -> pure Nothing
    State.Held x -> pure (Just x)
    State.Unusable why -> fail ("Invalid " ++ kind ++ ": " ++ why)

-- A single durable record moves the entire group between stages. Even
-- the first failed start cannot leave its siblings at different stages.
turnFile :: FilePath
turnFile = state </> "operation"

journal :: Worker -> IO (Maybe Journal)
journal w = do
  pending <- readState @Journal turnFile
  pure (pending >>= \j -> if w.name `elem` map fst (priors j) then Just j else Nothing)

clear :: NonEmpty Worker -> IO ()
clear group = do
  removeFile turnFile
  F.syncPath state
  mapM_ (F.removeIfExists . backup) group

complete :: NonEmpty Worker -> String -> IO ()
complete group result = mapM_ (\w -> record w result) group >> clear group

backup :: Worker -> FilePath
backup w = (roots ++ "-previous") </> w.name

-- The outcome of the last maintenance and the seconds of its phases, from
-- which the worker's metrics are rendered.
record :: Worker -> String -> IO ()
record w msg = do
  now <- getPOSIXTime
  previous <- saved @Value w "status"
  save w "status" (object ["desired" .= w.bundle, "result" .= msg, "time" .= (realToFrac now :: Double), "phases" .= Object (phasesOf previous)])
  report w

phasesOf :: Maybe Value -> K.KeyMap Value
phasesOf status = case fmap (`API.field` "phases") status of
  Just (Object o) -> o
  _ -> K.empty

note :: NonEmpty Worker -> Key.Key -> Word64 -> IO ()
note group phase start = do
  end <- getMonotonicTimeNSec
  forM_ group $ \w -> do
    status <- saved @Value w "status"
    let fields = case status of
          Just (Object o) -> o
          _ -> K.empty
        seconds = fromIntegral (end - start) / 1e9 :: Double
    save w "status" (Object (K.insert "phases" (Object (K.insert phase (toJSON seconds) (phasesOf status))) fields))

-- The live generation decides which bundle is due, not the one that asked
-- for a turn: a failed or revoked deployment leaves the previous one live.
-- While the API servers do not allow its kubelet yet, the older one is.
report :: Worker -> IO ()
report w = do
  actual <- selected w
  live <- find ((== w.name) . (.name)) <$> members current
  desired <- wantedBundle (fromMaybe w live)
  status <- saved @Value w "status"
  retired <- isRetired w
  let result = T.takeWhile (/= ':') (maybe "" (`API.txt` ["result"]) status)
      sample name labels value = name <> labelled labels <> " " <> T.pack (show value)
      labelled [] = ""
      labelled ls = "{" <> T.intercalate "," [k <> "=\"" <> v <> "\"" | (k, v) <- ls] <> "}"
      family name samples = ("# TYPE " <> name <> " gauge") : samples
      metrics =
        -- A retired worker never selects a bundle again.
        concat [family "idr_kubernetes_worker_bundle_selected" [sample "idr_kubernetes_worker_bundle_selected" [] (if actual == desired then 1 else 0 :: Int)] | not retired]
          ++ concat
            [ family "idr_kubernetes_worker_maintenance_result" [sample "idr_kubernetes_worker_maintenance_result" [("result", result)] (1 :: Int)]
            | not (T.null result)
            ]
          ++ concat [family "idr_kubernetes_worker_maintenance_timestamp_seconds" [sample "idr_kubernetes_worker_maintenance_timestamp_seconds" [] t] | Just (Number t) <- [fmap (`API.field` "time") status]]
          ++ family "idr_kubernetes_worker_maintenance_phase_seconds" [sample "idr_kubernetes_worker_maintenance_phase_seconds" [("phase", Key.toText k)] n | (k, Number n) <- K.toList (phasesOf status)]
  publishFile (path w "prom") (pure metrics)

selected :: Worker -> IO (Maybe FilePath)
selected w = F.optionalFile (getSymbolicLinkTarget (roots </> w.name))

-- Without a bundle, the worker uses no selection.
select :: Worker -> IO ()
select w = wantedBundle w >>= maybe (F.removeIfExists link >> F.syncPath roots) (pin link)
  where
    link = roots </> w.name

programFile :: FilePath
programFile = "kubelet.json"

kubeletOf :: FilePath -> IO (Maybe Kubelet)
kubeletOf bundle = do
  found <- F.optionalFile (load @Kubelet (bundle </> programFile))
  forM_ found $ \k -> check (k.version == 1) "Unknown kubelet selection"
  pure found

minor :: Text -> IO (Int, Int)
minor v = case mapM (readMaybe . T.unpack) (T.splitOn "." v) of
  Just [a, b] -> pure (a, b)
  _ -> fail ("Unknown Kubernetes version " ++ T.unpack v)

-- Whether maintenance can move the worker's Pods.
coordinated :: Worker -> Bool
coordinated w = isJust w.client && not w.staticPods

-- The selected kubelet, and the one of a newer minor version of Kubernetes
-- that shall replace it. Kubernetes supports that only on a drained worker, and
-- only once every API server runs the new version.
upgrade :: Worker -> IO (Maybe (Kubelet, Kubelet))
upgrade w = selected w >>= upgradeFrom w

upgradeFrom :: Worker -> Maybe FilePath -> IO (Maybe (Kubelet, Kubelet))
upgradeFrom w bundle = do
  before <- maybe (pure Nothing) kubeletOf bundle
  proposed <- maybe (pure Nothing) kubeletOf w.bundle
  case (before, proposed) of
    (Just old, Just new) | coordinated w -> do
      newer <- (<) <$> minor old.kubernetes <*> minor new.kubernetes
      pure (if newer then Just (old, new) else Nothing)
    _ -> pure Nothing

-- What keeps a system made for the new kubelet from running the old one.
missing :: Kubelet -> Kubelet -> [String]
missing old new =
  filter (`notElem` new.paths) old.paths
    ++ ["room for its " ++ show pods ++ " Pods" | Just pods <- [old.maxPods], Just slots <- [new.podSlots], pods > slots]
    ++ ["a budget that it has not selected" | Just required <- [new.reservations], maybe True (\own -> any (`notElem` own) required) old.reservations]

-- Whether the version check lets the kubelet of a bundle start. Without
-- maintenance, a deployment replaces a running kubelet whatever its version.
permitted :: Worker -> Maybe FilePath -> IO Bool
permitted w bundle = case w.versionCheck of
  Nothing -> pure True
  Just version ->
    F.optionalFile (T.strip . T.decodeUtf8 <$> B.readFile version.passed) >>= \case
      Nothing -> pure False
      Just passed | coordinated w -> do
        kubelet <- maybe (pure Nothing) kubeletOf bundle
        maybe (pure True) (\k -> (<=) <$> minor k.kubernetes <*> minor passed) kubelet
      Just _ -> pure True

-- The bundle that the worker should have now: its configured one, or the
-- selected one for as long as the version check holds back a newer kubelet.
wantedBundle :: Worker -> IO (Maybe FilePath)
wantedBundle w =
  upgrade w >>= \case
    Just (old, new) | null (missing old new) -> permitted w w.bundle >>= \ok -> if ok then pure w.bundle else selected w
    _ -> pure w.bundle

-- Whether a new bundle can take over the selection without a turn: when only
-- the kubelet's program or its settings changed, a restart applies them.
interchangeable :: Worker -> FilePath -> FilePath -> IO Bool
interchangeable w old new = do
  names <- mapM (fmap (sort . filter (/= programFile)) . listDirectory) [old, new]
  same <- case names of
    [xs, ys] | xs == ys -> and <$> mapM (\x -> identical (old </> x) (new </> x)) xs
    _ -> pure False
  versions <- mapM (fmap (fmap (.kubernetes)) . kubeletOf) [old, new]
  pure (same && (not (coordinated w) || and (zipWith (==) versions (drop 1 versions))))

-- Store paths change with their build inputs, contents only with the bundle.
identical :: FilePath -> FilePath -> IO Bool
identical a b = do
  links <- mapM pathIsSymbolicLink [a, b]
  directories <- mapM doesDirectoryExist [a, b]
  case (links, directories) of
    ([True, True], _) -> (==) <$> getSymbolicLinkTarget a <*> getSymbolicLinkTarget b
    ([False, False], [True, True]) -> do
      names <- mapM (fmap sort . listDirectory) [a, b]
      case names of
        [xs, ys] | xs == ys -> and <$> mapM (\x -> identical (a </> x) (b </> x)) xs
        _ -> pure False
    ([False, False], [False, False]) -> do
      modes <- mapM (fmap executable . getPermissions) [a, b]
      contents <- mapM B.readFile [a, b]
      pure (and (zipWith (==) modes (drop 1 modes)) && and (zipWith (==) contents (drop 1 contents)))
    _ -> pure False

-- An interchangeable bundle takes over the selection without a turn.
adopt :: Worker -> IO ()
adopt w = do
  actual <- selected w
  case (actual, w.bundle) of
    (Just old, Just new) | old /= new -> do
      same <- interchangeable w old new
      when same (select w >> report w)
    _ -> pure ()

pin :: FilePath -> FilePath -> IO ()
pin link dir = do
  exists <- doesDirectoryExist dir
  check exists "The kubelet bundle must be a directory"
  F.removeIfExists (link ++ ".next")
  createDirectoryLink dir (link ++ ".next")
  renameFile (link ++ ".next") link
  F.syncPath (takeDirectory link)

-- A disabled or inactive unit skips the framework's application guard.
-- Require positive evidence from the outgoing runtime and CNI too.
active :: [String] -> IO ()
active = mapM_ (\unit -> callChild "systemctl" ["is-active", "--quiet", unit])

-- An ExecCondition, such as a version gate, can hold back a kubelet. The
-- worker then waits for its turn until the kubelet runs, as when the same
-- deployment brings what the condition waits for, and while it starts. A
-- kubelet that waits to restart after a failure fails the turn at once.
startPending :: Worker -> IO (Maybe String)
startPending w = do
  out <- lines <$> readChild "systemctl" ["show", "-p", "ActiveState", "-p", "SubState", "-p", "Result", unit]
  let has = all (`elem` out)
  pure $
    if any (\s -> has ["SubState=" ++ s]) ["condition", "start-pre", "start", "start-post"]
      then Just ("Waiting for " ++ unit ++ " to start")
      else
        if has ["ActiveState=inactive", "Result=exec-condition"]
          then Just ("Waiting for a start condition of " ++ unit ++ " to let it start")
          else Nothing
  where
    unit = w.kubeletUnit ++ ".service"

inactive :: Worker -> IO ()
inactive w = do
  status <- readChild "systemctl" ["show", "-p", "ActiveState", "--value", w.kubeletUnit ++ ".service"]
  -- Kubelet can exit with an error when it is asked to stop.
  check (status `elem` ["inactive\n", "failed\n"]) "Kubelet must have stopped"

closed :: Worker -> IO ()
closed w = do
  op <- journal w
  retirement <- saved @Bool w "retired"
  check (fmap (stageOf w) op == Just Closed || retirement == Just True) "Worker admission must remain closed"
  inactive w

runtime :: Worker -> String
runtime w = w.runtimeUnit ++ ".service"

guarded :: Worker -> [String]
guarded w = [runtime w, w.kubeletUnit ++ ".service", w.cniLifetime]

verify :: Worker -> IO ()
verify w = do
  closed w
  active [runtime w, w.cniUnit ++ ".service", w.cniLifetime]
  callChild "idr-shared-mounts" (["verify", current </> guards] ++ guarded w)

binding :: Worker -> IO Binding
binding w = do
  i <- load @Identity w.identityFile
  b <- load @Binding w.bindingFile
  check (i.version == 1 && not (null i.nodeIPs) && b.version == 1 && b.nodeName == i.nodeName && validName b.nodeName) "Worker identity no longer matches enrollment"
  pure b

pendingAdmission :: String -> IO a
pendingAdmission why = logLine why >> exitWith (ExitFailure 75)

-- The parent explicitly distinguishes a pending Service probe (75)
-- from errors in credentials, configuration and the probe itself.
admissionReady :: Worker -> IO ()
admissionReady w = do
  forM_ [runtime w, w.cniUnit ++ ".service", w.cniLifetime, w.kubeletUnit ++ ".service"] $ \unit -> do
    status <- readChild "systemctl" ["show", "-p", "ActiveState", "--value", unit]
    when (status `elem` ["inactive\n", "activating\n", "deactivating\n", "reloading\n"]) (pendingAdmission ("Waiting for " ++ unit))
    check (status == "active\n") ("Unhealthy worker unit " ++ unit)
  case w.readyCheck of
    [] -> fail "Missing readiness check"
    command : args ->
      rawSystem command args >>= \case
        ExitSuccess -> pure ()
        ExitFailure 75 -> pendingAdmission "Waiting for the worker Service probe"
        result -> fail ("Worker readiness check failed: " ++ show result)

-- Use a short-lived helper in the parent's network namespace with its
-- DNS view. Consume each request once, including on systemd restarts.
rpc :: NonEmpty Worker -> Ticket -> Action -> IO Reply
rpc group ticket action = rpcWith (claimed group) Nothing group ticket action

-- Only a worker that is about to accept Pods states what it supports.
claimed :: NonEmpty Worker -> IO Claims
claimed group = Map.fromList <$> mapM claim (NE.toList group)

rpcWith :: IO Claims -> Maybe [ProviderProof] -> NonEmpty Worker -> Ticket -> Action -> IO Reply
rpcWith evidence checkedProviders group@(w :| _) ticket action = withFileLock (path w "rpc.lock") Exclusive $ \_ -> do
  when (action == Admit) $ do
    op <- journal w
    when (isJust op) (pendingAdmission "Worker maintenance in progress")
    Nothing <- saved @Bool w "retired"
    admissionReady w
  -- Without a turn, a wrong key or registration should show soon.
  persist (if action == Probe then 15 else 60) $ do
    claims <- if action `elem` [Admit, Certify, Restore, Finish] then evidence else pure Map.empty
    requestID <- nonce
    save w "request" (requestID, fmap (.name) group, Request ticket action checkedProviders claims)
    callChild "systemctl" ["start", w.name ++ "-drain-rpc.service"]
    response <- saved w "reply"
    case response of
      Just (key, Collect history msg) | key == requestID && action `elem` [Step, Undo] -> do
        result <- trySync (mapM_ (collect history) group)
        pure (either (Waiting . displayException) (const msg) result)
      Just (key, msg) | key == requestID -> pure msg
      _ -> fail "Missing maintenance reply"

-- The controller and the API servers can restart during a turn, often in the
-- same deployment. The turn is recorded in the cluster, so a repeated request
-- continues where a lost one stopped.
persist :: Word64 -> IO Reply -> IO Reply
persist seconds ask = getMonotonicTimeNSec >>= loop
  where
    loop start = do
      result <- trySync ask
      now <- getMonotonicTimeNSec
      let again why = logLine ("Asking the drain controller again: " ++ why) >> threadDelay 2000000 >> loop start
          patient = now - start < seconds * 1000000000
      case result of
        Left e | patient -> again (displayException e)
        Right (Fault why) | patient -> again why
        _ -> either throwIO pure result

-- Ask the live worker. Its configuration alone does not prove that the
-- running kubelet and runtime support a capability.
claim :: Worker -> IO (Text, Map.Map Text Claim)
claim w = do
  b <- binding w
  found <- Map.traverseWithKey probe w.capabilities
  pure (b.nodeName, found)
  where
    probe _ [] = fail "Missing capability command"
    probe name (cmd : args) = do
      (code, out, err) <- timed 60 (tryChild cmd args "")
      let value = T.strip (T.pack out)
      case code of
        ExitSuccess -> check (validCapability value) ("Invalid value of capability " ++ T.unpack name) >> pure (Supports value)
        ExitFailure 1 -> logLine ("Worker " ++ w.name ++ " does not support " ++ T.unpack name ++ ": " ++ err) >> pure Lacks
        ExitFailure 75 -> pure Undetermined
        _ -> fail ("Cannot determine capability " ++ T.unpack name ++ ": " ++ err)

client :: Worker -> IO ()
client w = do
  renameFile (path w "request") (path w "claimed")
  Just (key, names, req) <- saved @(Text, NonEmpty String, Request) w "claimed"
  group <- mapM local names
  bs <- mapM binding group
  check (req.ticket.bindings == bs) "Worker registration changed"
  clients <- mapM (maybe (fail "No drain authority configured") pure . (.client)) group
  -- A controller that is restarting must not leave a failed unit to a switch.
  reply <-
    Transport.request clients req `catch` \e ->
      if isUserError e
        then throwIO e
        else do
          let why = "Cannot reach the drain controller: " ++ displayException e
          logLine why
          pure (unavailable req.action why)
  save w "reply" (key, reply)

retry :: IO Reply -> (Reply -> Bool) -> IO ()
retry action done = loop ""
  where
    loop lastMessage = do
      reply <- action
      case reply of
        _ | done reply -> pure ()
        Waiting msg -> do
          when (lastMessage /= msg) (logLine msg)
          threadDelay 1000000
          loop msg
        _ -> fail (show reply)

ready :: Worker -> IO ()
ready w = do
  active [runtime w, w.cniUnit ++ ".service", w.cniLifetime, w.kubeletUnit ++ ".service"]
  case w.readyCheck of
    cmd : args -> callChild cmd args
    [] -> fail "Missing readiness check"

crEmpty :: Worker -> IO Bool
crEmpty w = do
  ids <- readChild "crictl" ["--config=/dev/null", "--runtime-endpoint=unix://" ++ w.runtimeSocket, "pods", "-q"]
  pure (null ids)

daemonOnly :: [Text] -> Worker -> IO Bool
daemonOnly allowed w = do
  out <- readChild "crictl" ["--config=/dev/null", "--runtime-endpoint=unix://" ++ w.runtimeSocket, "pods", "-o", "json"]
  doc <- decodeIO @Value (T.encodeUtf8 (T.pack out))
  let field (Object obj) k = maybe Null id (K.lookup k obj)
      field _ _ = Null
  case fromJSON @[Value] (field doc "items") of
    Error _ -> fail "Unknown sandbox listing"
    Success pods -> pure (all (\p -> field (field p "metadata") "uid" `elem` map String allowed) pods)

-- Kubelet normally keeps the latest dead sandbox for a Pod still
-- present in the API. Never request Stop or force removal. A completed
-- Never-restart launcher cannot start new containers in a stopped sandbox.
collect :: [(Text, Text, Text, Text)] -> Worker -> IO ()
collect history w = do
  b <- binding w
  let cri args = readChild "crictl" (["--config=/dev/null", "--runtime-endpoint=unix://" ++ w.runtimeSocket] ++ args)
      query args key = do
        raw <- cri (args ++ ["-o", "json"])
        doc <- decodeIO @Value (T.encodeUtf8 (T.pack raw))
        API.list (API.field doc key)
      valid i = T.length i == 64 && T.all isHexDigit i
  sandboxes <- query ["pods"] "items"
  forM_ sandboxes $ \sandbox -> do
    let m = API.field sandbox "metadata"
        uid = API.txt m ["uid"]
        sid = API.txt sandbox ["id"]
    when ((b.nodeName, API.txt m ["namespace"], API.txt m ["name"], uid) `elem` history) $ do
      check (valid sid && API.txt sandbox ["state"] == "SANDBOX_NOTREADY") "Waiting for retired launcher sandbox shutdown"
      containers <- query ["ps", "-a", "--pod", T.unpack sid] "containers"
      forM_ containers $ \c ->
        check
          ( valid (API.txt c ["id"])
              && API.txt c ["podSandboxId"] == sid
              && API.txt c ["state"] == "CONTAINER_EXITED"
              && API.txt c ["labels", "io.kubernetes.pod.uid"] == uid
          )
          "Waiting for retired launcher containers to exit"
      forM_ containers $ \c -> cri ["rm", "--keep-logs", T.unpack (API.txt c ["id"])] >> pure ()
      _ <- cri ["rmp", T.unpack sid]
      logLine ("Collected stopped launcher sandbox " ++ T.unpack sid)

-- The root directory of kubelet's mount view, and a check that it was the
-- worker's until then. The isolated worker's init keeps the same mount
-- view across kubelet restarts.
kubeletView :: Worker -> Text -> String -> IO (FilePath, IO ())
kubeletView w name leader = case w.runtimeFile of
  Nothing -> pure host
  Just file -> do
    r <- load @Runtime file
    check (r.version == 1 && r.unit == T.pack w.name && r.node == name) "Runtime description of another worker"
    case (r.isolation, r.init) of
      ("host", Nothing) -> pure host
      ("userNamespace", Just i) -> pure (root (show i.pid), alive i)
      _ -> fail "Unknown isolation of the worker runtime"
  where
    root process = "/proc/" ++ process ++ "/root"
    host = (root leader, pure ())
    -- No other process can have had this PID before one that still has it.
    alive i = do
      stat <- F.optionalFile (B.readFile ("/proc/" ++ show i.pid ++ "/stat"))
      -- The second field is a name in parentheses, which can contain spaces.
      let fields = maybe [] (BC.words . snd . BC.breakEnd (== ')')) stat
      check (drop 19 (take 20 fields) == [BC.pack (show i.startTime)]) "The described worker runtime has ended"

-- A Ready report can outlive a crashed handler. Verify the same
-- container IDs and actual listeners in this worker's kubelet view.
verifyProvider :: NonEmpty Worker -> ProviderProof -> IO ()
verifyProvider group (ProviderProof name uid ids sockets) = do
  matches <- filterM (\w -> (== name) . (.nodeName) <$> binding w) (NE.toList group)
  [w] <- pure matches
  raw <- readChild "crictl" ["--config=/dev/null", "--runtime-endpoint=unix://" ++ w.runtimeSocket, "ps", "-o", "json"]
  doc <- decodeIO @Value (T.encodeUtf8 (T.pack raw))
  running <- API.list (API.field doc "containers")
  let matchesID i c = API.txt c ["state"] == "CONTAINER_RUNNING" && API.txt c ["id"] == i && API.txt c ["labels", "io.kubernetes.pod.uid"] == uid
  check (not (null ids) && all (\i -> any (matchesID i) running) ids) "Provider containers not running in this worker"
  process <- words <$> readChild "systemctl" ["show", "--property=MainPID", "--value", w.kubeletUnit ++ ".service"]
  [pid] <- pure process
  check (all isDigit pid && pid /= "0") "Missing kubelet process"
  (root, settled) <- kubeletView w name pid
  forM_ sockets $ \relative -> do
    check
      ( any (`T.isPrefixOf` relative) ["device-plugins/kubevirt-", "plugins/", "plugins_registry/"]
          && T.isSuffixOf ".sock" relative
          && not (".." `T.isInfixOf` relative)
          && not (T.any (== '\0') relative)
      )
      "Invalid provider socket"
    let socket = root ++ "/var/lib/kubelet/" ++ T.unpack relative
    timed 3 $ bracket (N.socket N.AF_UNIX N.Stream N.defaultProtocol) N.close (\s -> N.connect s (N.SockAddrUnix socket))
  settled

recoverProviders :: NonEmpty Worker -> Ticket -> Action -> IO ()
recoverProviders group ticket action = do
  held <- newIORef Nothing
  -- The wait asks once a second. The final release always asks anew.
  let recent =
        readIORef held >>= \case
          Just (time, claims) -> do
            now <- getMonotonicTimeNSec
            if now - time < 10000000000 && all (notElem Undetermined . Map.elems) (Map.elems claims) then pure claims else renew
          Nothing -> renew
      renew = do
        claims <- claimed group
        now <- getMonotonicTimeNSec
        writeIORef held (Just (now, claims))
        pure claims
  timed (deadline group) $ retry (checkNext recent) (\case Done -> True; _ -> False)
  where
    checkNext recent =
      rpcWith recent Nothing group ticket action >>= \case
        CheckProviders proofs -> localCheck proofs
        Done | action == Restore -> localCheck []
        reply -> pure reply
    localCheck proofs = do
      result <- trySync (mapM_ (verifyProvider group) proofs >> unless (action == Cancel) (mapM_ ready group))
      case result of
        Left e -> pure (Waiting (displayException e))
        Right () -> rpcWith (claimed group) (Just proofs) group ticket Finish

-- End a turn before the worker stops. Cancel may settle an acknowledged
-- eviction. It must never advance to another Pod, even when the last Step
-- response was lost. The worker was open before the turn, so its own Service
-- probe has no say.
cancelDrain :: NonEmpty Worker -> Journal -> IO ()
cancelDrain group j = do
  ps <- partsOf group j
  forM_ ps $ \(ws, t) -> do
    held <-
      if j.stage == Acquiring
        then
          rpc ws t Resolve >>= \case
            Done -> pure False
            CheckProviders _ -> pure True
            Held -> pure True
            reply -> fail (show reply)
        else pure True
    when held (recoverProviders ws t Cancel)
  complete group "cancelled"

prepare :: NonEmpty Worker -> Journal -> IO ()
prepare group opened = drain group opened >>= \j -> close group j {stage = Closed}

-- Never remove a sandbox to make progress. Kubelet garbage collection
-- needs the old CRI, CNI and volume providers while it finishes teardown.
drain :: NonEmpty Worker -> Journal -> IO Journal
drain group opened = do
  let j = opened {stage = Draining}
  writeState turnFile j
  ps <- partsOf group j
  let advance ws t =
        rpc ws t Step >>= \case
          CheckDaemons uids -> do
            gone <- and <$> mapM (daemonOnly uids) ws
            if gone
              then
                rpc ws t Withdraw >>= \case
                  Held -> pure (Waiting "DaemonSet eviction admitted")
                  answer -> pure answer
              else pure (Waiting "Waiting for application sandbox teardown")
          Held -> pure (Waiting "Eviction admitted")
          Empty -> do
            empty <- idle ws
            -- Kubelet collects sandboxes once a minute. Nothing but this
            -- worker can make progress meanwhile, so spare the controller
            -- and the API most of the repeated checks.
            if empty then foldM unreleased Empty ws else settle ws (9 :: Int) >> pure (Waiting "Waiting for kubelet sandbox garbage collection")
          other -> pure other
      idle ws = and <$> mapM crEmpty ws
      settle ws n = when (n > 0) $ do
        threadDelay 1000000
        empty <- idle ws
        unless empty (settle ws (n - 1))
      unreleased reply w = foldM (inUse w) reply w.releaseChecks
      inUse _ (Waiting why) _ = pure (Waiting why)
      inUse _ _ [] = fail "Missing release check command"
      inUse w reply (cmd : args) = do
        (code, _, err) <- timed 60 (tryChild cmd args "")
        pure (if code == ExitSuccess then reply else Waiting ("Worker " ++ w.name ++ " still holds resources: " ++ err))
      each [] = pure Nothing
      each ((ws, t) : rest) = timeout (deadline ws * 1000000) (retry (advance ws t) (\case Empty -> True; _ -> False)) >>= maybe (pure (Just "Worker drain timed out")) (const (each rest))
  -- Other workers wait for these turns, so end them whatever went wrong.
  result <- trySync (each (NE.toList ps))
  let abort why = logLine ("Cancelling the drain: " ++ why) >> cancelDrain group j >> fail why
  either (abort . displayException) (mapM_ abort) result
  pure j

-- Stop the drained workers. Confirming again is harmless. Done ends a turn
-- that the cluster no longer records.
close :: NonEmpty Worker -> Journal -> IO ()
close group j = writeState turnFile j >> confirmClosed group j

confirmClosed :: NonEmpty Worker -> Journal -> IO ()
confirmClosed group j = do
  forM_ group $ \w -> callChild "systemctl" ["stop", w.kubeletUnit ++ ".service"]
  mapM_ verify group
  ps <- partsOf group j
  forM_ ps $ \(ws, t) ->
    rpc ws t Confirm >>= \case
      Empty -> pure ()
      Done -> pure ()
      reply -> fail (show reply)

-- A retired worker stays closed in every later generation. Its Pods leave
-- as in any drain, and its Node stays cordoned for the registrar.
retireWorker :: FilePath -> Worker -> IO ()
retireWorker live w = do
  -- Its kubelet starts only once the identity is published. Without it, the
  -- worker has not run since boot and retires as at a boot. Marked first,
  -- the kubelet cannot start after the test.
  save w "retired" True
  published <- doesFileExist w.identityFile
  if not published
    then record w "retired"
    else do
      removeFile (path w "retired")
      F.syncPath state
      byTurn
  where
    byTurn = case w.client of
      Just _ ->
        waitForTurn group $ withTurn group group live live False $ \phase j ->
          phase "drain" (drain group j >>= \d -> confirmRetirement group d {stage = Retiring})
      Nothing -> do
        callChild "systemctl" ["stop", kubelet]
        save w "retired" True
        trySync (verify w) >>= \case
          Right () -> record w "retired"
          Left e -> do
            removeFile (path w "retired")
            callChild "systemctl" ["start", kubelet]
            fail ("Without a drain controller, move the Pods of worker " ++ w.name ++ " before its retirement: " ++ displayException e)
    group = w :| []
    kubelet = w.kubeletUnit ++ ".service"

-- Once the controller has marked the Node, the registrar can retire the
-- worker's identity as soon as the kubelet stops. Until the controller has
-- answered, a running kubelet keeps that identity valid for another attempt.
confirmRetirement :: NonEmpty Worker -> Journal -> IO ()
confirmRetirement group j = do
  writeState turnFile j
  running <- and <$> mapM (\w -> (== ExitSuccess) <$> rawSystem "systemctl" ["is-active", "--quiet", w.kubeletUnit ++ ".service"]) group
  ps <- partsOf group j
  answer <- trySync (mapM (\(ws, t) -> rpc ws t Retire) ps)
  let why = either displayException show answer
      confirmed = \case
        Done -> True
        _ -> False
  case answer of
    Right replies | all confirmed replies -> pure ()
    _ | running -> fail ("The drain controller has not confirmed the retirement: " ++ why)
    _ -> logLine ("Retiring without the drain controller's confirmation: " ++ why)
  forM_ group $ \w -> save w "retired" True
  forM_ group $ \w -> callChild "systemctl" ["stop", w.kubeletUnit ++ ".service"]
  complete group "retired"

-- A worker that is retired after a shutdown does not have to return first.
-- It has drained and stopped, so it gives up its share of the turn, and the
-- others return without it. The checks run before the first retirement. An
-- interrupted attempt starts over.
depart :: IO () -> Inventory -> IO ()
depart checks inventory = do
  here <- members current
  leaving <- filterM (\w -> (||) <$> isRetired w <*> listed inventory w) here
  let present name = name `elem` map (.name) here
      stays name = present name && name `notElem` map (.name) leaving
  pending <- readState @Journal turnFile
  forM_ pending $ \j -> when (j.reboot && j.stage `elem` [Closed, Opening] && not (all (stays . fst) (priors j))) $ do
    checks
    returning <- if j.stage == Opening then recall here j else pure (NE.toList j.parts)
    let parts = returning ++ j.away
        named p = [w | (name, _) <- NE.toList p.prior, w <- here, w.name == name]
        gone p = NE.nonEmpty =<< (named <$> shareOf (not . stays) p)
    forM_ parts $ \p -> do
      forM_ (gone p) $ \ws -> do
        forM_ ws $ \w -> do
          save w "retired" True
          callChild "systemctl" ["stop", w.kubeletUnit ++ ".service"]
        -- The controller divides only a parked turn. Without its answer, the
        -- registrar retires the worker later by itself.
        when (all (present . fst) p.prior) $ forM_ (NE.nonEmpty (named p)) $ \group -> park group j {parts = p :| [], away = []}
        forM_ (shareOf (`elem` fmap (.name) ws) p) $ \share ->
          trySync (rpc ws share.ticket Retire) >>= \case
            Right Done -> pure ()
            answer -> logLine ("Retiring without the drain controller's confirmation: " ++ either displayException show answer)
        mapM_ (`record` "retired") ws
    -- A boot can already have removed a worker's service with its retirement.
    maybe (removeFile turnFile >> F.syncPath state) (\rest -> writeState turnFile j {parts = rest, away = [], stage = Closed}) (NE.nonEmpty (mapMaybe (shareOf stays) parts))
    forM_ (filter (not . stays) (map fst (priors j))) $ \name -> F.removeIfExists ((roots ++ "-previous") </> name)

-- Ends a return that does not succeed, and stops its workers again. The turns
-- that this has not ended.
recall :: [Worker] -> Journal -> IO [Part]
recall here j = do
  group <- maybe (fail "Worker membership changed during maintenance") pure (NE.nonEmpty here)
  ps <- partsOf group j
  ended <- mapM (uncurry undo) ps
  let open = [(p, ws) | ((p, (ws, _)), False) <- NE.toList (NE.zip (NE.zip j.parts ps) ended)]
  forM_ (NE.nonEmpty open) $ \rest -> close (sconcat (fmap snd rest)) j {parts = fmap fst rest, stage = Closed}
  pure (map fst open)

-- Workers that do not return after a shutdown stay away from a deployment,
-- which can bring what they lack. Why they do, unless their turns have ended.
stayAway :: NonEmpty Worker -> SomeException -> IO (Maybe String)
stayAway group e =
  readState @Journal turnFile >>= \case
    Just j | j.reboot -> do
      open <- if j.stage == Opening then recall (NE.toList group) j else pure (NE.toList j.parts)
      case NE.nonEmpty (open ++ j.away) of
        Nothing -> Nothing <$ clear group
        Just rest -> Just (displayException e) <$ writeState turnFile j {parts = rest, away = [], stage = Closed}
    _ -> throwIO e

deadline :: NonEmpty Worker -> Int
deadline = minimum . fmap (.timeoutSeconds)

finish :: NonEmpty Worker -> Journal -> IO ()
finish group j = do
  prepareReturn group j
  writeState turnFile j {stage = Opening}
  reopen group j

prepareReturn :: NonEmpty Worker -> Journal -> IO ()
prepareReturn group j = do
  applied <- canonicalizePath current
  check (applied == j.target) "Host activated an unexpected generation"
  mapM_ select group
  -- Node condition timestamps use whole seconds. Separate the stopped
  -- kubelet's final report from the first status sync on restart.
  threadDelay 1000000

reopen :: NonEmpty Worker -> Journal -> IO ()
reopen group j = do
  ps <- partsOf group j
  let returning = sconcat (fmap fst ps)
  startWorkers returning
  forM_ ps $ \(ws, t) -> recoverProviders ws t Restore
  complete returning "ready"

startWorkers :: NonEmpty Worker -> IO ()
startWorkers = mapM_ (\w -> callChild "systemctl" ["start", w.kubeletUnit ++ ".service"])

withStatus :: NonEmpty Worker -> IO a -> IO a
withStatus group action = do
  mapM_ (\w -> record w "waiting") group
  trySync action
    >>= either
      ( \e -> do
          mapM_ (\w -> record w ("failed: " ++ displayException e)) group
          throwIO e
      )
      pure

attempt :: NonEmpty Worker -> NonEmpty Worker -> FilePath -> FilePath -> Maybe (IO ()) -> Word64 -> IO (Maybe String)
attempt old new previous target change = withTurn old new previous target (isJust change) $ \phase j -> do
  phase "drain" (prepare old j)
  mapM_ (phase "switch") change
  phase "return" (finish new j)

-- A waiting background worker releases the host lock between attempts.
-- After acquiring a turn the lock spans stop, activation and recovery.
-- Nothing means done, otherwise the reason to ask again.
withTurn :: NonEmpty Worker -> NonEmpty Worker -> FilePath -> FilePath -> Bool -> ((Key.Key -> IO () -> IO ()) -> Journal -> IO ()) -> Word64 -> IO (Maybe String)
withTurn old new previous target coupled work since = withStatus new $ do
  check (not (any (.staticPods) old || any (.staticPods) new)) "Automatic drain cannot close static Pod sources"
  pending <- mapM startPending old
  case foldr (<|>) Nothing pending of
    Just why -> pure (Just why)
    Nothing -> do
      forM_ old $ \w -> active [runtime w, w.cniLifetime, w.cniUnit ++ ".service", w.kubeletUnit ++ ".service"]
      planned <- clusters old
      -- The clusters that an earlier attempt took keep their turns.
      held <-
        readState @Journal turnFile >>= \case
          Nothing -> pure []
          Just j
            | j == journalOf j.parts && map (map fst . NE.toList . (.prior)) (NE.toList j.parts) `isPrefixOf` map (map (.name) . NE.toList) (NE.toList planned) -> pure (NE.toList j.parts)
            | otherwise -> fail "Unsettled worker maintenance. Check idr-kubernetes-drain status"
      case (NE.nonEmpty held, drop (length held) (NE.toList planned)) of
        (_, ws : rest) -> next held ws rest
        (Just parts, []) -> run parts
        (Nothing, []) -> fail "No worker to take a turn for"
  where
    journalOf parts = Journal parts [] previous target coupled False Acquiring
    run parts = do
      let phase name action = getMonotonicTimeNSec >>= \start -> action >> note new name start
      note new "wait" since
      work phase (journalOf parts)
      pure Nothing
    next held ws rest =
      (askTurn journalOf held ws Nothing `onException` giveBack old) >>= \case
        Granted parts -> maybe (run parts) (\(w, more) -> next (NE.toList parts) w more) (uncons rest)
        Again why -> pure (Just why)
        Unanswered why -> pure (Just why)
        Denied why -> do
          forM_ (NE.nonEmpty held) (cancelDrain old . journalOf)
          fail why

data Grant = Granted (NonEmpty Part) | Again String | Unanswered String | Denied String

-- A grant whose answer got lost must not outlive the attempt.
giveBack :: NonEmpty Worker -> IO ()
giveBack group = void (trySync (readState @Journal turnFile >>= mapM_ (cancelDrain group)))

-- Asks one cluster's controller for its turn, after the turns already held.
askTurn :: (NonEmpty Part -> Journal) -> [Part] -> NonEmpty Worker -> Maybe (NonEmpty Text) -> IO Grant
askTurn journalOf held ws volumes = do
  proof <- Ticket <$> mapM binding ws <*> nonce <*> pure "" <*> pure volumes
  rpc ws proof Probe >>= \case
    Busy -> pure (Again busy)
    Waiting why -> pure (Unanswered why)
    Stale old halted -> endForgotten old halted >> pure (Again "Ended a maintenance turn that this machine no longer knew")
    Offer revision -> do
      prior <- forM ws $ \w -> do
        bundle <- selected w
        forM_ bundle (pin (backup w))
        pure (w.name, bundle)
      let part = Part proof {revision = revision} prior
          parts = foldr NE.cons (part :| []) held
      -- The grant can outlive either end of the TLS connection.
      writeState turnFile (journalOf parts)
      rpc ws part.ticket Begin >>= \case
        Held -> pure (Granted parts)
        Busy -> forget >> pure (Again busy)
        Waiting why -> forget >> pure (Again why)
        Refused why -> forget >> pure (Denied why)
        reply -> fail (show reply)
    reply -> fail (show reply)
  where
    busy = "Another worker holds the maintenance turn"
    forget = do
      maybe (removeFile turnFile >> F.syncPath state) (writeState turnFile . journalOf) (NE.nonEmpty held)
      mapM_ (F.removeIfExists . backup) ws

-- The job gets the time since which the worker waits for a turn.
waitForTurn :: NonEmpty Worker -> (Word64 -> IO (Maybe String)) -> IO ()
waitForTurn group job =
  waitForAdmission (deadline group) job
    >>= mapM_
      ( \why -> do
          -- The clusters already held give their turns back.
          leftover <- readState @Journal turnFile
          forM_ leftover $ \j -> when (j.stage == Acquiring) (cancelDrain group j)
          mapM_ (\w -> record w ("failed: " ++ why)) group
          fail ("Timed out waiting for a maintenance turn: " ++ why)
      )

-- The deadline applies only between attempts. Once admitted, the drain
-- and the worker's return each have their own full timeout.
waitForAdmission :: Int -> (Word64 -> IO (Maybe String)) -> IO (Maybe String)
waitForAdmission seconds job = do
  start <- getMonotonicTimeNSec
  let expired = (>= start + fromIntegral seconds * 1000000000) <$> getMonotonicTimeNSec
      loop before =
        job start >>= \case
          Nothing -> pure Nothing
          Just why -> do
            when (why /= before) (logLine why)
            done <- expired
            unless done (threadDelay 1000000)
            out <- expired
            if out then pure (Just why) else loop why
  loop ""

-- A queued change waits as long as it takes and tries again after a
-- failure, until it applies or a newer deployment replaces it.
persevere :: Worker -> (Word64 -> IO (Maybe String)) -> IO ()
persevere w job = getMonotonicTimeNSec >>= loop (1 :: Int) (60 :: Int) ""
  where
    loop pause backoff before since =
      trySync (job since) >>= \case
        Right Nothing -> pure ()
        Right (Just why) -> do
          when (why /= before) (logLine why)
          threadDelay (pause * 1000000)
          loop (min 60 (pause * 2)) backoff why since
        Left e -> do
          logLine ("Trying the queued change of " ++ w.name ++ " again in " ++ show backoff ++ " seconds: " ++ displayException e)
          threadDelay (backoff * 1000000)
          getMonotonicTimeNSec >>= loop 1 (min 3600 (backoff * 2)) ""

fingerprints :: FilePath -> Worker -> IO [Text]
fingerprints system w = do
  doc <- load @Value (system </> guards)
  let get (Object o) k = maybe Null id (K.lookup k o)
      get _ _ = Null
  check (get doc "version" == Number 1) "Unknown IDR service guard format"
  mapM
    ( \unit -> do
        let entry = get (get doc "state") (Key.fromString unit)
        case (get entry "fingerprint", fromJSON @[String] (get entry "check")) of
          (String fingerprint, Success (_ : _)) -> pure fingerprint
          _ -> fail ("Missing application guard on " ++ unit)
    )
    (guarded w)

data Activation = Activation {from :: FilePath, to :: FilePath, sharedNames :: [String], synchronous :: [String], awaiting :: Bool} deriving (Generic, FromJSON, ToJSON)

activationFile :: FilePath
activationFile = state </> "activation"

reverseOf :: FilePath -> IO [String]
reverseOf target = do
  previous <- canonicalizePath current
  pending <- readState @Activation activationFile
  pure $ case pending of
    Just a | a.from == target && a.to == previous -> a.sharedNames
    _ -> []

data Change = Change Worker Worker Bool

-- A boot applies the changes when the workers start, without a turn.
changes :: Bool -> FilePath -> [Worker] -> Inventory -> IO ([Worker], [Change])
changes booting target old inventory = do
  reversing <- reverseOf target
  fmap (partitionEithers . concat) $
    mapM
      ( \w -> do
          retired <- isRetired w
          leaving <- listed inventory w
          pending <- journal w
          let next = find ((== w.name) . (.name)) inventory.workers
          when (any (.reboot) pending && not leaving && any (isNothing . (.client)) next) $
            fail ("Wait for worker " ++ w.name ++ " to return from its shutdown before removing its drain controller, or retire it")
          case next of
            -- A retired worker stays closed in any generation. Its retirement
            -- proved it empty, and its other units cannot run once the
            -- registrar has retired it too.
            Just _ | retired -> pure []
            Nothing | retired -> closed w >> pure []
            -- A live switch retires it first, a boot at its first start.
            _ | leaving -> pure [Left w]
            Nothing -> do
              known <- isJust <$> nodeOf w
              unless known $ fail ("Worker " ++ w.name ++ " has no binding or published identity. Let its node service publish the identity before removing it")
              fail ("List the Node of worker " ++ w.name ++ " in idr.kubernetes-drain.retire." ++ w.name ++ " before removing it")
            Just n -> do
              check (guarded w == guarded n && w.identityFile == n.identityFile && (w.bindingFile == n.bindingFile || isNothing w.client || isNothing n.client) && w.cniUnit == n.cniUnit) "A worker cannot be renamed or move its identity: retire it and add a new one"
              a <- fingerprints current w
              b <- fingerprints target n
              let disruptive = a /= b || w.runtimeSocket /= n.runtimeSocket
              actual <- selected w
              status <- readChild "systemctl" ["show", "-p", "ActiveState", "--value", w.kubeletUnit ++ ".service"]
              -- The kubelet selects its first bundle when it first starts.
              let unstarted = isNothing actual && isJust w.bundle && status `elem` ["inactive\n", "failed\n"]
              -- A root without a configured bundle waits for a turn that drops it.
              check (unstarted || isJust actual || isNothing w.bundle) "Worker bundle root unavailable"
              same <- case (actual, n.bundle) of
                _ | unstarted -> pure True
                (Just running, Just new) | running /= new -> interchangeable n running new
                _ -> pure (actual == n.bundle)
              upgrading <- isJust <$> upgrade n
              -- The old kubelet runs on after the switch, unless a drain that
              -- the switch waits for brings the new one.
              lacking <-
                if same || (disruptive && not upgrading)
                  then pure []
                  else do
                    kubelets <- mapM (maybe (pure Nothing) kubeletOf) [actual, n.bundle]
                    pure (concat [missing k new | [Just k, Just new] <- [kubelets]])
              started <- doesFileExist (startedMarker w.name)
              when (not booting && (disruptive || not same) && (isNothing w.client || isNothing n.client)) $ fail "Enable worker rolling with its controller in a separate deployment before changing worker resources"
              let rollingBack = w.name `elem` reversing || any (\j -> (j.previous == target || j.target == target) && j.stage `elem` [Closed, Opening]) pending
              when (not booting && started && not rollingBack && not (null lacking)) $ fail ("The kubelet of worker " ++ w.name ++ " runs on after the switch until its turn to change, but this deployment changes what it needs: " ++ intercalate ", " lacking ++ ". Deploy that separately, or activate this deployment with a reboot")
              when (not booting && disruptive && not n.wait && not rollingBack) $ fail ("Cannot isolate " ++ unwords [unit | (unit, x, y) <- zip3 (guarded w) a b, x /= y] ++ " from host activation. Storage, placement, device and runtime guard changes require a nonzero or null idr.kubernetes-drain.rolling.wait")
              pure [Right (Change w n disruptive) | disruptive || not same]
      )
      old

-- The kubelets of a booted generation select its bundles at their first
-- start, and graceful shutdown has ended the Pods. A live switch needs a turn,
-- unless the worker is absent: it returns on any generation.
preflight :: FilePath -> String -> IO ()
preflight target verb = do
  old <- members current
  (_, plan) <- inventoryOf target >>= changes (verb == "boot") target old
  unless (verb == "boot") $ forM_ plan $ \(Change w _ disruptive) -> when disruptive $ do
    pending <- journal w
    check (any (\j -> absent w j || (j.stage == Closed && target == j.target)) pending) ("Worker " ++ w.name ++ " requires a coordinated live switch")
    verify w

hostLock :: FilePath
hostLock = "/run/idr-kubernetes-drain.lock"

locked :: IO a -> IO a
locked action = withFileLock hostLock Exclusive (const action)

-- Nothing if another maintenance keeps the host lock past the wait.
lockedWithin :: Int -> IO a -> IO (Maybe a)
lockedWithin seconds action =
  tryLockFile hostLock Exclusive >>= \case
    Just l -> Just <$> (action `finally` unlockFile l)
    Nothing | seconds > 0 -> threadDelay 1000000 >> lockedWithin (seconds - 1) action
    Nothing -> pure Nothing

-- The generation that boots next, unless someone chooses another.
profile :: FilePath
profile = "/nix/var/nix/profiles/system"

-- At a shutdown, each cluster's workers drain in its turn as in a
-- deployment, and the turns last until the workers return after the boot. A
-- cluster whose turn does not come within the wait, as when all machines
-- shut down at once, stops its workers without a drain.
shutdown :: IO ()
shutdown = do
  next <- doesPathExist profile >>= \found -> canonicalizePath (if found then profile else current)
  inventory <- inventoryOf next
  candidates <- members current >>= filterM drainable
  -- A worker that the next boot retires, removes or starts without its drain
  -- controller would never end its turn, and would hold up the siblings that
  -- share it. It stops without a drain.
  returning <- filterM (\w -> (any (\n -> n.name == w.name && isJust n.client) inventory.workers &&) . not <$> listed inventory w) candidates
  forM_ (NE.nonEmpty (filter ((`notElem` map (.name) returning) . (.name)) candidates)) $ \leaving ->
    undrained leaving "the generation that boots next retires or removes it, or has no drain controller for it"
  forM_ (NE.nonEmpty returning) $ \group -> do
    done <- lockedWithin (maximum (fmap (.shutdownWaitSeconds) group)) $ do
      pending <- readState @Journal turnFile
      if isJust pending
        then undrained group "an interrupted maintenance holds the workers"
        else do
          live <- canonicalizePath current
          let journalOf parts = Journal parts [] live live False True Acquiring
          start <- getMonotonicTimeNSec
          planned <- clusters group
          taken <- trySync (foldM (takeWithin journalOf) [] planned)
          case taken of
            Left e -> do
              giveBack group
              undrained group (displayException e)
            Right held -> forM_ (NE.nonEmpty held) $ \parts -> do
              let j = journalOf parts
              drained <- sconcat . fmap fst <$> partsOf group j
              note drained "wait" start
              stopping <- getMonotonicTimeNSec
              trySync (prepare drained j) >>= either (undrained drained . displayException) (const (note drained "drain" stopping >> void (park drained j)))
    when (isNothing done) (undrained group "another maintenance holds the machine")
  where
    drainable w = do
      retired <- isRetired w
      running <- (== ExitSuccess) <$> rawSystem "systemctl" ["is-active", "--quiet", w.kubeletUnit ++ ".service"]
      pure (isJust w.client && not w.staticPods && not retired && running)
    undrained ws why = do
      logLine ("Stopping without a drain: " ++ why)
      mapM_ (\w -> record w ("undrained: " ++ why)) ws
    -- Allow for another machine's drain, but do not wait that long when
    -- the cluster itself is down, as when a quorum has already stopped.
    takeWithin journalOf held ws = getMonotonicTimeNSec >>= \start -> loop start start ""
      where
        limit = fromIntegral (minimum (fmap (.shutdownWaitSeconds) ws)) * 1000000000
        loop start lastContact before =
          askTurn journalOf held ws Nothing >>= \case
            Granted parts -> pure (NE.toList parts)
            Again why -> wait Nothing why
            Unanswered why -> wait (Just lastContact) why
            Denied why -> undrained ws why >> pure held
          where
            wait lost why = do
              now <- getMonotonicTimeNSec
              let contact = fromMaybe now lost
              if now - start >= limit || now - contact >= 60000000000
                then undrained ws why >> pure held
                else do
                  when (why /= before) (logLine why)
                  threadDelay 1000000
                  loop start contact why

-- Once the workers have stopped, other workers of their clusters can take
-- the turns until these return. Without an answer, a turn stays held until
-- the boot asks again. Whether every turn is parked.
park :: NonEmpty Worker -> Journal -> IO Bool
park group j = do
  ps <- partsOf group j
  fmap and . forM ps $ \(ws, t) ->
    trySync (rpc ws t Park) >>= \case
      Right Done -> pure True
      result -> False <$ logLine ("Keeping the maintenance turn until the return: " ++ either displayException show result)

-- The workers of a shutdown wait for their turns again to return, unless the
-- cluster no longer records a turn. If one does not come, the workers stay
-- stopped and park again the turns already taken.
reclaim :: NonEmpty Worker -> Journal -> IO ()
reclaim group j = do
  ps <- partsOf group j
  forM_ ps (\(ws, t) -> timed (deadline ws) (retry (rpc ws t Reclaim) (\case Held -> True; Done -> True; _ -> False))) `onException` park group j

-- The last start condition of the kubelet of an absent worker leaves this
-- file when all the others let the kubelet start. The first removes it.
startable :: Worker -> FilePath
startable w = "/run/idr-kubernetes-drain" </> (w.name ++ ".startable")

-- Why the kubelets of absent workers cannot start, as a start shows: a start
-- condition, such as a version check, or a unit that the kubelet needs holds
-- it back before the drain's own hold, which runs last.
heldBack :: NonEmpty Worker -> IO (Maybe String)
heldBack group = foldr (<|>) Nothing <$> mapM probe (NE.toList group)
  where
    probe w = do
      let unit = w.kubeletUnit ++ ".service"
      running <- (== ExitSuccess) <$> rawSystem "systemctl" ["is-active", "--quiet", unit]
      if running
        then pure Nothing
        else do
          F.removeIfExists (startable w)
          _ <- rawSystem "systemctl" ["start", "--no-block", unit]
          settled <- settle unit (50 :: Int)
          released <- doesFileExist (startable w)
          pure (if released then Nothing else Just (if settled then unit ++ " cannot start yet" else "Waiting for the start of " ++ unit))
    settle unit n = do
      job <- readChild "systemctl" ["show", "-p", "Job", "--value", unit]
      if all isSpace job || n <= 0 then pure (all isSpace job) else threadDelay 200000 >> settle unit (n - 1)

-- The host lock covers the whole return. Only writing its journal has to
-- be serial across clusters. Each cluster must be marked Opening before
-- its first kubelet starts, and kept there until the last release.
comeBack :: NonEmpty Worker -> Journal -> IO (Maybe String)
comeBack group j = do
  gate <- newMVar ()
  slots <- newQSem 8
  let change part opening = withMVar gate $ \_ -> do
        Just currentTurn <- readState @Journal turnFile
        let stateOfPart p = if currentTurn.stage == Opening && p `elem` currentTurn.parts then Lock.Starting else Lock.ParkedPart
            allParts = NE.toList currentTurn.parts ++ currentTurn.away
            transition p = Recovery.advance (clusterOf p == clusterOf part) opening (stateOfPart p)
            grouped = [(p, transition p) | p <- allParts]
            pending = [p | (p, Lock.ParkedPart) <- grouped]
            readyParts = NE.nonEmpty [p | (p, Lock.Starting) <- grouped]
        check (part `elem` allParts && all ((/= Lock.Invalid) . snd) grouped) "Inconsistent cluster return"
        case (readyParts, NE.nonEmpty pending) of
          (Just ps, _) -> writeState turnFile j {stage = Opening, parts = NE.sortWith clusterOf ps, away = pending}
          (_, Just ps) -> writeState turnFile j {stage = Closed, parts = ps, away = []}
          _ -> removeFile turnFile >> F.syncPath state
      resumePart part = trySync $ bracket_ (waitQSem slots) (signalQSem slots) $ do
        let one = j {parts = part :| [], away = [], stage = Closed}
        (ws, ticket) <- NE.head <$> partsOf group one
        let started = j.stage == Opening && part `elem` j.parts
        held <- if started then pure Nothing else heldBack ws
        when (isNothing held) $ do
          unless started $ do
            reclaim ws one
            confirmClosed ws one
            prepareReturn ws one
            change part True
          startWorkers ws
          recoverProviders ws ticket Restore
          mapM_ (\w -> record w "ready") ws
          change part False
          mapM_ (F.removeIfExists . backup) ws
        pure held
  -- A failed probe or lost controller must not cancel another cluster's
  -- return. Propagate the failure after its siblings have made progress.
  results <- mapConcurrently resumePart (NE.toList j.parts ++ j.away)
  case partitionEithers results of
    (err : _, _) -> throwIO err
    ([], held) -> pure (foldr (<|>) Nothing held)

-- Waits up to a minute for starts of the kubelets that only the drain holds
-- back, as when whoever held them back starts them.
awaitRelease :: NonEmpty Worker -> IO ()
awaitRelease group = loop (30 :: Int)
  where
    loop n = do
      threadDelay 2000000
      released <- and <$> mapM (doesFileExist . startable) group
      unless (released || n <= 1) (loop (n - 1))

-- Ends a turn of workers here that this machine no longer knows, as after a
-- restore of the cluster's store. It cancels the drain, or returns the
-- workers that the turn had stopped. Nothing here records the turn, so the
-- next request finds it again if this attempt fails.
endForgotten :: Ticket -> Bool -> IO ()
endForgotten old halted = do
  here <- members current
  bound <- forM here $ \w -> (,) w <$> trySync (binding w)
  group <- forM old.bindings $ \b -> case [w | (w, Right own) <- bound, own == b] of
    w : _ -> pure w
    [] -> fail ("A maintenance turn of " ++ T.unpack b.nodeName ++ " holds its cluster, but this machine has no such worker")
  logLine ("Ending a maintenance turn that this machine no longer knew: " ++ unwords (map (.name) (NE.toList group)))
  when halted $ forM_ group $ \w -> callChild "systemctl" ["start", w.kubeletUnit ++ ".service"]
  recoverProviders group old (if halted then Restore else Cancel)

-- Ends the turn that this machine records if nothing completes it any more.
-- While the machine records none, asks for the turns of its clusters, so that
-- a turn which it no longer knows ends even without maintenance here. The
-- unit resume ends the turn of a shutdown.
checkForgotten :: IO ()
checkForgotten = do
  checked <-
    lockedWithin 0 $
      readState @Journal turnFile >>= \case
        Nothing -> askForgotten >> queueUpgrades
        Just j | j.reboot -> pure ()
        Just _ -> interrupted >>= mapM_ (uncurry endAbandoned)
  when (isNothing checked) (logLine "Another maintenance holds the machine")
  where
    -- All work on a turn holds the host lock, except between a failed
    -- activation and its rollback, which can still complete the turn. The
    -- rollback follows once the attempt to return the workers has run out of
    -- time.
    endAbandoned group j = do
      now <- getCurrentTime
      written <- getModificationTime turnFile
      when (now `diffUTCTime` written > fromIntegral (600 + sum (fmap (.timeoutSeconds) group))) $ do
        live <- canonicalizePath current
        case settleTurn live group j of
          Left why -> logLine ("Cannot end the interrupted maintenance turn: " ++ why)
          Right end -> logLine "Ending a maintenance turn that nothing completes any more" >> end
    askForgotten = do
      candidates <- members current >>= filterM (\w -> (isJust w.client &&) . not <$> isRetired w)
      bound <- filterM (fmap (either (const False) (const True)) . trySync . binding) candidates
      groups <- maybe (pure []) (fmap NE.toList . clusters) (NE.nonEmpty bound)
      forM_ groups $ \ws -> do
        probe <- Ticket <$> mapM binding ws <*> nonce <*> pure "" <*> pure Nothing
        trySync (rpc ws probe Probe) >>= \case
          Right (Stale old halted) -> endForgotten old halted
          Right _ -> pure ()
          Left e -> logLine ("Cannot ask for the maintenance turn: " ++ displayException e)

-- A cancelled shutdown leaves the workers closed. They return as after a
-- boot, which can wait for their turns, and the unit tries again until then.
resumeAfterShutdown :: IO ()
resumeAfterShutdown = callChild "systemctl" ["restart", "--no-block", "idr-kubernetes-drain-resume.service"]

-- The PersistentVolumes that the worker has to stage again, or why a check
-- does not know them yet.
outdated :: Worker -> IO (Either String [Text])
outdated w = do
  found <- forM w.restageChecks $ \case
    [] -> fail "Missing restage check command"
    cmd : args -> do
      (code, out, err) <- timed 60 (tryChild cmd args "")
      case code of
        ExitSuccess -> do
          let names = filter (not . T.null) (map T.strip (T.lines (T.pack out)))
          check (all validName names) "Invalid PersistentVolume name from a restage check"
          pure (Right names)
        ExitFailure 75 -> pure (Left (unwords (words err)))
        _ -> fail ("Restage check failed: " ++ err)
  pure (nub . concat <$> sequence found)

-- Moves the Pods of the volumes that the worker has to stage again, as after
-- a replaced key, in the cluster's turn. The host lock is free while the
-- worker waits for the turn. Without one in time, the next run tries again.
restage :: String -> IO ()
restage name = do
  w <- local name
  found <- outdated w
  either (logLine . ("Cannot tell which volumes to stage again: " ++)) (const (pure ())) found
  forM_ (either (const Nothing) NE.nonEmpty found) $ \volumes -> do
    start <- getMonotonicTimeNSec
    let expired = (>= start + fromIntegral w.timeoutSeconds * 1000000000) <$> getMonotonicTimeNSec
        loop _ _ [] = pure ()
        loop pause before batches = do
          (failed, waiting) <- partitionEithers . concat <$> mapM attemptBatch batches
          forM_ (uncons waiting) $ \((_, why), _) -> do
            when (why /= before) (logLine why)
            late <- expired
            if late
              then logLine "No maintenance turn to stage volumes again within the deadline"
              else threadDelay (pause * 1000000) >> loop (min 60 (pause * 2)) why (map fst waiting)
          unless (null failed) (fail (unlines failed))
        -- A refusal precedes the cordon. Bisect only refused batches, so
        -- one immovable Pod cannot hold back unrelated volumes. Each half
        -- takes its own turn and rechecks the driver's list under the lock.
        attemptBatch batch = do
          late <- expired
          if late
            then pure [Right (batch, "Timed out waiting to stage volumes again")]
            else
              locked (restageOnce name start batch) >>= \case
                Staged -> pure []
                Later why -> pure [Right (batch, why)]
                Refusal refused why -> case NE.splitAt (NE.length refused `div` 2) refused of
                  (x : xs, y : ys) -> do
                    logLine ("Trying smaller groups of volumes: " ++ why)
                    (++) <$> attemptBatch (x :| xs) <*> attemptBatch (y :| ys)
                  _ -> pure [Left ("Cannot stage " ++ T.unpack (NE.head refused) ++ " again: " ++ why)]
    loop (5 :: Int) "" [volumes]

data Staging = Staged | Later String | Refusal (NonEmpty Text) String

restageOnce :: String -> Word64 -> NonEmpty Text -> IO Staging
restageOnce name since wanted = do
  w <- local name
  retired <- isRetired w
  running <- (== ExitSuccess) <$> rawSystem "systemctl" ["is-active", "--quiet", w.kubeletUnit ++ ".service"]
  pending <- readState @Journal turnFile
  case pending of
    _ | retired || isNothing w.client -> pure Staged
    -- Under the host lock, nothing continues such a turn: it was stopped.
    Just j | restaging j && j.stage `elem` [Acquiring, Draining] -> do
      group <- mapM (local . fst) (sconcat (fmap (.prior) j.parts))
      cancelDrain group j
      pure (Later "Cancelled an unfinished turn to stage volumes again")
    Just _ -> pure (Later "Waiting for other maintenance of the machine")
    Nothing
      | not running -> pure (Later "Waiting for the kubelet")
      | otherwise ->
          outdated w >>= \case
            Left why -> pure (Later ("Waiting for the volumes to stage again to be known: " ++ why))
            Right found -> maybe (pure Staged) (claimTurn w) (NE.nonEmpty (filter (`elem` found) (NE.toList wanted)))
  where
    claimTurn w volumes = do
      live <- canonicalizePath current
      let group = w :| []
          journalOf parts = Journal parts [] live live False False Acquiring
      (askTurn journalOf [] group (Just volumes) `onException` giveBack group) >>= \case
        Again why -> pure (Later why)
        Unanswered why -> pure (Later why)
        Denied why -> record w ("failed: " ++ why) >> pure (Refusal volumes why)
        Granted parts -> do
          note group "wait" since
          trySync (restaged group volumes (journalOf parts)) >>= either (\e -> record w ("failed: " ++ displayException e) >> throwIO e) pure
          pure Staged

-- The cordon keeps the Pods' successors away until the kubelet has unstaged
-- the volumes, which it does once no Pod on the worker uses them.
restaged :: NonEmpty Worker -> NonEmpty Text -> Journal -> IO ()
restaged group volumes opened = do
  moving <- getMonotonicTimeNSec
  let j = opened {stage = Draining}
  writeState turnFile j
  ps <- partsOf group j
  let advance ws t =
        rpc ws t Step >>= \case
          Held -> pure (Waiting "Eviction admitted")
          reply -> pure reply
      unstaged = all (either (const False) (not . any (`elem` volumes))) <$> mapM outdated group
      settle said =
        unstaged >>= \done -> unless done $ do
          unless said (logLine "Waiting for the kubelet to unstage the volumes")
          threadDelay 2000000
          settle True
      end ws t = timed (deadline ws) $ do
        retry (advance ws t) (\case Empty -> True; _ -> False)
        settle False
        retry (rpc ws t Finish) (\case Done -> True; _ -> False)
  result <- trySync (mapM_ (uncurry end) ps)
  case result of
    Left e -> do
      logLine ("Cancelling the turn to stage volumes again: " ++ displayException e)
      cancelDrain group j
      throwIO e
    Right () -> note group "drain" moving >> complete group "restaged"

publisherGate, deployedMarker :: FilePath
publisherGate = "/run/idr-kubernetes-drain/hold-publishers"
deployedMarker = "/run/idr-kubernetes-drain/deployed"

-- Left by the first successful start of the worker's kubelet since the boot.
startedMarker :: String -> FilePath
startedMarker name = "/run/idr-kubernetes-drain" </> (name ++ ".started")

publish :: FilePath -> IO ()
publish target = do
  inventory <- load @Inventory (target </> "etc/idr-kubernetes-drain.json")
  F.removeIfExists publisherGate
  forM_ inventory.postRecoveryUnits $ \unit -> do
    callChild "systemctl" ["restart", unit]
    active [unit]

-- Readiness-waiting publishers must not compete with a worker that is
-- stopped, or one whose capacity is still advertised at the old budget.
-- Keep the exact reverse generation eligible even after a failed publisher.
restoreGate :: IO ()
restoreGate = do
  receipt <- readState @Activation activationFile
  when (any (.awaiting) receipt) (F.touch publisherGate)

postRecovery :: Activation -> IO ()
postRecovery a = do
  live <- canonicalizePath current
  check (live == a.to) "Cannot publish another generation"
  forM_ a.synchronous $ \name -> do
    w <- local name
    selected w >>= \v -> check (v == w.bundle) "Finish remaining budget turns before publishing"
  publish live
  writeState activationFile a {awaiting = False}

-- What these units wait for can need further worker turns, here or on
-- another machine. The caller has ended its own and left the host lock.
awaitRollouts :: [String] -> IO ()
awaitRollouts units = forM_ units $ \unit -> do
  code <- rawSystem "systemctl" ["start", unit]
  unless (code == ExitSuccess) $ do
    _ <- rawSystem "systemctl" ["status", "--no-pager", "--full", unit]
    fail ("The workers are back in service, but " ++ unit ++ " failed")

-- Withdraws the daemon Pods that a return has restored. Whether the return had
-- ended its turn before.
undo :: NonEmpty Worker -> Ticket -> IO Bool
undo ws t = timed (deadline ws) settle
  where
    settle =
      rpc ws t Undo >>= \case
        Done -> pure True
        CheckProviders _ -> recoverProviders ws t Restore >> pure True
        Held -> settle
        Waiting _ -> threadDelay 1000000 >> settle
        CheckDaemons ids -> do
          gone <- and <$> mapM (daemonOnly ids) ws
          when gone $
            rpc ws t Withdraw >>= \case
              Held -> pure ()
              Waiting _ -> pure ()
              answer -> fail (show answer)
          threadDelay 1000000 >> settle
        Empty -> do
          idle <- and <$> mapM crEmpty ws
          if idle then pure False else threadDelay 1000000 >> settle
        answer -> fail (show answer)

-- Re-applying the previous system after a failed start is permitted only
-- under the same grant, after withdrawing any restored daemon Pods again.
rollback :: NonEmpty Worker -> Journal -> FilePath -> IO () -> IO Bool
rollback owners j target original = do
  check (j.previous == target && j.stage `elem` [Opening, Closed]) "Unsettled maintenance. Check idr-kubernetes-drain status"
  incoming <- members target
  after <- mapM (\w -> maybe (fail "Missing rollback owner") pure (find ((== w.name) . (.name)) incoming)) owners
  live <- canonicalizePath current
  ps <- partsOf owners j
  let back = j {stage = Closed, target = if j.coupled then target else live}
  released <- if j.stage == Opening then mapM (uncurry undo) ps else pure (False <$ ps)
  case NE.nonEmpty [p | (p, False) <- NE.toList (NE.zip j.parts released)] of
    Nothing -> do
      -- A lost final response may already have released this ticket.
      pending <- readState @Journal turnFile
      when (pending == Just j) (complete owners "released")
      -- An isolated launch still needs a fresh, synchronous reverse turn.
      unless j.coupled $ forM_ (NE.zip owners after) $ \(w, wanted) -> do
        currentBundle <- selected w
        when (currentBundle /= wanted.bundle) $ do
          let rollbackWorker = w {bundle = wanted.bundle}
          waitForTurn (w :| []) (attempt (w :| []) (rollbackWorker :| []) target live Nothing)
      pure True
    Just rest
      | rest == j.parts -> do
          close owners back
          restored <- mapM (priorBundle j) (if j.coupled then after else owners)
          when j.coupled original
          finish restored back
          pure (not j.coupled)
      | otherwise -> do
          -- Other clusters have released their turns on the live generation.
          -- The rest returns to it too, and fresh turns take the way back.
          let names = map fst (concatMap (NE.toList . (.prior)) rest)
              ahead = j {parts = rest, stage = Closed, target = live}
          returning <- maybe (fail "Missing rollback owner") pure (NE.nonEmpty (NE.filter ((`elem` names) . (.name)) owners))
          close returning ahead
          finish returning ahead
          mapM_ (F.removeIfExists . backup) owners
          pure True

priorBundle :: Journal -> Worker -> IO Worker
priorBundle j w = do
  Just old <- pure (lookup w.name (priors j))
  kept <- F.optionalFile (getSymbolicLinkTarget (backup w))
  check (kept == old) "Lost or changed rollback bundle"
  pure w {bundle = old}

-- A newer kubelet that does not get ready gives way to the one before it, so
-- that the worker returns and others can take the turn. The queue tries again.
-- Returns whether this has ended the turn.
giveWay :: NonEmpty Worker -> String -> IO Bool
giveWay group why =
  readState @Journal turnFile >>= \case
    Just j
      | w :| [] <- group,
        [(_, prior)] <- priors j,
        not (j.coupled || restaging j),
        -- A reboot's turn is closed until it holds the cluster's turn again.
        j.stage == Opening || (j.stage == Closed && not j.reboot) -> do
          replaced <- maybe False (null . uncurry missing) <$> upgradeFrom w prior
          when replaced $ do
            logLine ("Returning to the previous kubelet of " ++ w.name ++ ": " ++ why)
            ps <- partsOf group j
            returned <- if j.stage == Opening then and <$> mapM (uncurry undo) ps else pure False
            if returned
              then complete group "ready"
              else do
                close group j {stage = Closed}
                restored <- mapM (priorBundle j) group
                finish restored j
                record w ("failed: " ++ why)
                -- It ended once the newer kubelet was selected.
                forM_ w.versionCheck $ \version -> callChild "systemctl" ["restart", version.unit]
          pure replaced
    _ -> pure False

interrupted :: IO (Maybe (NonEmpty Worker, Journal))
interrupted = do
  localWorkers <- members current
  owners <- filterM (fmap isJust . journal) localWorkers
  forM (NE.nonEmpty owners) $ \group -> do
    Just j <- journal (NE.head group)
    check (sort (map fst (priors j)) == sort (map (.name) owners)) "Worker membership changed during maintenance"
    pure (group, j)

-- How to end an interrupted turn on the live generation, and why it has to
-- wait if it does. A deployment can still complete a turn that has stopped
-- the workers for its switch, unless the machine restarted since. A turn
-- without a switch, and a reboot's, ends whenever it is found. A return that
-- began on another generation starts over with the bundles of the live one.
settlement :: Bool -> FilePath -> NonEmpty Worker -> Journal -> Either String (IO (Maybe String))
settlement restarted live group interruptedTurn =
  case Recovery.recover j.stage j.reboot several restarted moved j.coupled (live == j.target) (live == j.previous) of
    Lock.ResumeParts -> Right $ do
      when moved $ do
        ps <- partsOf group j
        mapM_ select (sconcat (fmap fst ps))
        writeState turnFile j
      comeBack group j
    Lock.RetirePart -> end (confirmRetirement group j)
    Lock.Reopen -> end (reopen group j)
    Lock.SelectLive -> end (finish group onLive)
    Lock.RefuseOpen -> Left "Refusing to reopen a different generation"
    Lock.ConfirmTarget -> end (close group j >> finish group j)
    Lock.ConfirmPrior -> end $ do
      close group j
      restored <- mapM (priorBundle j) group
      finish restored j {target = live}
    Lock.ConfirmLive -> end (close group onLive >> finish group onLive)
    Lock.WaitSwitch -> Left ("Reactivate the verified previous system: " ++ j.previous)
    Lock.CancelPart -> end (cancelDrain group j)
    Lock.CancelLive -> end $ do
      -- The gate has held a draining worker's kubelet back since the boot.
      when (j.stage == Draining) $ do
        mapM_ select group
        writeState turnFile onLive
        startWorkers group
      cancelDrain group onLive
    Lock.RefuseCancel -> Left "Refusing to cancel on a different generation"
  where
    j = onGeneration live interruptedTurn
    several = not (null j.away) || NE.length j.parts > 1
    moved = j.stage == Opening && live /= openedOn live interruptedTurn
    end action = Right (Nothing <$ orGiveWay action)
    -- A turn that a reboot interrupted ends on whichever generation booted.
    onLive = j {previous = live, target = live, coupled = False}
    orGiveWay action = trySync action >>= either (\e -> giveWay group (displayException e) >>= \done -> unless done (throwIO e)) pure

-- Ends an interrupted turn, and completes the activation that waited for it.
settleTurn :: FilePath -> NonEmpty Worker -> Journal -> Either String (IO ())
settleTurn live group j = (>>= proceed) <$> settlement False live group j
  where
    proceed waiting = do
      forM_ waiting $ \why -> logLine ("The workers return by themselves once their kubelets can start: " ++ why)
      pending <- readState @Activation activationFile
      let returned = j.stage == Opening || (j.stage == Closed && not j.reboot)
      forM_ pending $ \a -> when (a.awaiting && a.to == live && returned) (reconcile a (NE.toList group))

-- A rollback restores what was selected, which may predate the
-- returning generation's queued budget. Check the live roots again.
-- Identical bundles are adopted only on the live generation, so that a turn
-- records, and a rollback restores, the bundle that the old one selected.
reconcile :: Activation -> [Worker] -> IO ()
reconcile a targets = do
  settled <- isNothing <$> readState @Journal turnFile
  when settled (members current >>= mapM_ adopt)
  pending <- filterM (\w -> (&&) <$> ((/= w.bundle) <$> selected w) <*> (not <$> isRetired w)) targets
  let defer w
        | w.name `notElem` a.synchronous = pure True
        | Just seconds <- w.waitSeconds,
          seconds > 0,
          w.name `notElem` a.sharedNames = do
            -- A single worker cannot hold a partial set of cluster turns.
            why <- waitForAdmission (min seconds w.timeoutSeconds) job
            forM_ why $ \reason -> logLine ("Queued the budget of " ++ w.name ++ " after waiting for a turn: " ++ reason)
            pure (isJust why)
        | otherwise = False <$ waitForTurn group job
        where
          group = w :| []
          job = attempt group group a.from a.to Nothing
  queued <- filterM defer pending
  -- Save the queue before marking activation complete. The background
  -- jobs cannot take the host lock until the switch releases it.
  forM_ queued $ \w -> queue a.to a.from w
  when a.awaiting $ postRecovery a {synchronous = filter (`notElem` map (.name) queued) a.synchronous}

queue :: FilePath -> FilePath -> Worker -> IO ()
queue target previous w = do
  record w "queued"
  key <- nonce
  save w "queue" key
  enqueue target previous w key

-- Queues the newer kubelets that no deployment has queued, as when a worker
-- has returned with its older one after a boot.
queueUpgrades :: IO ()
queueUpgrades = do
  live <- canonicalizePath current
  candidates <- members current >>= filterM (fmap isJust . upgrade)
  forM_ candidates $ \w -> do
    retired <- isRetired w
    queued <- saved @Text w "queue"
    unless (retired || isJust queued) (queue live live w)

enqueue :: FilePath -> FilePath -> Worker -> Text -> IO ()
enqueue target previous w key = callChild "systemd-run" ["--collect", "--quiet", "--property=Restart=on-abnormal", "--property=RestartForceExitStatus=SIGTERM", "--property=RestartSec=60", target </> "sw/bin/idr-kubernetes-drain", "background", target, previous, w.name, T.unpack key]

activate :: FilePath -> FilePath -> [String] -> IO ()
activate target prog args = do
  let original = do
        code <- rawSystem prog args
        unless (code == ExitSuccess) (exitWith code)
  case args of
    verb : _ | verb `elem` ["switch", "test"] -> (>>= awaitRollouts) . locked $ do
      bypass <- lookupEnv "NIXOS_NO_CHECK"
      check (bypass /= Just "1") "Worker rollout requires pre-switch checks"
      -- The first activation after a boot ends an interrupted turn as resume
      -- does. Until one has, resume keeps trying too. Any activation ends a
      -- turn that a shutdown left, as when the shutdown was cancelled.
      deployed <- doesFileExist deployedMarker
      live <- canonicalizePath current
      inventory <- inventoryOf target
      let checks = forM_ inventory.preDrainChecks $ \(cmd :| argv) -> callChild cmd argv
      depart checks inventory
      -- Absent workers whose kubelets cannot start yet stay stopped and need
      -- no turn: they return later on the generation that is live then, with
      -- its bundles.
      away <-
        interrupted >>= \case
          Just (group, j) | not deployed || j.reboot -> do
            waiting <- trySync (either (const (pure Nothing)) id (settlement True live group j)) >>= either (stayAway group) pure
            case waiting of
              Nothing -> pure []
              Just why -> do
                logLine ("Leaving the workers stopped until their kubelets can start: " ++ why)
                -- Those of other clusters can have returned.
                maybe [] (map (.name) . NE.toList . fst) <$> interrupted
          _ -> pure []
      unless deployed $ do
        createDirectoryIfMissing False (takeDirectory deployedMarker)
        F.touch deployedMarker
      interrupted >>= mapM_ (\(group, j) -> when (j.stage == Retiring) (confirmRetirement group j))
      previous <- canonicalizePath current
      outgoing <- members current
      (due, proposed) <- changes False target outgoing inventory
      held <- filterM (\w -> (w.name `notElem` away &&) . isJust <$> journal w) outgoing
      running <- readState @Journal turnFile
      leftover <- readState @Activation activationFile
      -- What the API servers run decides when a newer kubelet starts, so the
      -- deployment does not wait for it.
      later <- map (.name) <$> filterM (fmap isJust . upgrade) inventory.workers
      let plan = filter (\(Change w _ _) -> w.name `notElem` away) proposed
          shared = [(w, n) | Change w n True <- plan]
          owned w = any ((== w.name) . (.name)) held
          targets = [n | n <- inventory.workers, owned n || any (\(Change _ w _) -> w.name == n.name) plan]
          workers = [w.name | w <- targets, w.name `notElem` later, w.wait || (owned w && any (not . (.coupled)) running)]
          gate = not (null held && null workers && null shared && null due) || any (.awaiting) leftover
          receipt = Activation previous target (map ((.name) . fst) shared) workers gate
          switch = do
            when gate (writeState activationFile receipt >> F.touch publisherGate)
            original
          fresh = do
            -- Before the switch, which can remove the worker's units.
            mapM_ (retireWorker previous) due
            case NE.nonEmpty shared of
              Nothing -> switch
              -- Workers of one cluster share its turn, and the switch waits
              -- for the turns of all their clusters.
              Just updates -> waitForTurn (fmap snd updates) (attempt (fmap fst updates) (fmap snd updates) previous target (Just switch))
          perform = do
            case NE.nonEmpty held of
              Nothing -> fresh
              Just owners -> do
                Just j <- journal (NE.head owners)
                check (sort (map fst (priors j)) == sort (map (.name) held)) "Worker membership changed during rollback"
                if j.stage `elem` [Acquiring, Draining] && previous == (if j.coupled then j.previous else j.target)
                  then cancelDrain owners j >> fresh
                  else do
                    -- An isolated sibling cannot share the reverse host turn.
                    check (if j.coupled then all (owned . fst) shared else all (not . owned . fst) shared) "Cannot change membership of a held host turn"
                    retryTurn <- rollback owners j target switch
                    when retryTurn fresh
            reconcile receipt targets
            -- A rollback or revocation can make another bundle due.
            members current >>= mapM_ report
      -- The full pre-switch checks require the workers to be closed.
      unless (null due && null shared) checks
      forM_ outgoing $ \w -> F.removeIfExists (path w "queue")
      if gate
        then do
          perform `finally` F.removeIfExists publisherGate
          pure inventory.postRecoveryWaits
        else F.removeIfExists publisherGate >> perform >> pure []
    _ -> original

-- Until a deployment since boot has ended the interrupted turn, nothing
-- else is still completing it or the activation. While absent workers wait
-- to return, deployments can take the host lock in between. The arguments are
-- the reason of the last wait and whether the turns are parked.
resume :: Maybe String -> Bool -> IO ()
resume before parked = do
  waiting <- locked $ do
    deployed <- doesFileExist deployedMarker
    live <- canonicalizePath current
    -- The booted generation can retire workers that drained before the boot.
    inventoryOf current >>= depart (pure ())
    -- A shutdown's turn ends whenever it is found, as after a cancelled shutdown.
    waiting <-
      interrupted >>= \case
        Just (group, j) | not deployed || j.reboot -> do
          why <- either (\why -> logLine why >> exitWith (ExitFailure 2)) id (settlement True live group j)
          forM why $ \reason -> do
            -- Those of other clusters can have returned.
            (rest, k) <- interrupted >>= maybe (fail "Lost the turn of absent workers") pure
            -- Also a turn that the shutdown could not park, until it is parked.
            (,,) rest reason <$> (if parked then pure True else park rest k)
        _ -> pure Nothing
    when (isNothing waiting && not deployed) $ do
      -- Queued changes continue. An activation that reconciles again replaces them.
      queued <- members current
      forM_ queued $ \w -> do
        key <- saved @Text w "queue"
        actual <- selected w
        retired <- isRetired w
        forM_ key $ \k -> when (actual /= w.bundle && not retired) (enqueue live live w k)
      pending <- readState @Activation activationFile
      forM_ pending $ \a -> when a.awaiting $ do
        if a.to == live
          then members current >>= reconcile a
          else when (a.from == live) (publish live >> writeState activationFile a {awaiting = False})
    when (isNothing waiting) queueUpgrades
    pure waiting
  case waiting of
    Nothing -> pure ()
    Just (group, why, done) -> do
      when (Just why /= before) (logLine ("The workers return once their kubelets can start: " ++ why))
      awaitRelease group
      resume (Just why) done

worker :: [String] -> IO ()
worker = \case
  "switch" : target : prog : args -> activate target prog args
  ["restore-gate"] -> restoreGate
  ["shutdown"] -> Shutdown.hold shutdown resumeAfterShutdown
  ["restage", name] -> restage name
  ["forgotten"] -> checkForgotten
  ["admit", name] -> enter name Admit
  ["certify", name] -> enter name Certify
  ["check", target, verb] -> preflight target verb
  ["rpc", name] -> local name >>= client
  ["closed", name] -> local name >>= closed
  ["drained", name, tool] -> do
    w <- local name
    closed w
    -- Its retirement proved the runtime empty. Once the registrar has
    -- retired the worker too, the runtime cannot start again, as after a
    -- reboot or a rollback to a generation that still has the worker.
    retired <- isRetired w
    unless retired (active [runtime w])
    callChild tool ["verify", current </> guards, runtime w]
  ["gate", name] -> do
    w <- local name
    _ <- F.private state
    op <- journal w
    retired <- saved @Bool w "retired"
    activeGeneration <- canonicalizePath current
    let blocked turn =
          let j = onGeneration activeGeneration turn
           in case j.stage of
                Closed -> True
                Retiring -> True
                Opening -> activeGeneration /= openedOn activeGeneration turn
                Acquiring -> False
                Draining -> activeGeneration /= (if j.coupled then j.previous else j.target)
    when (isJust retired) exitFailure
    -- The version check starts a kubelet that it held back once it can run.
    let admit bundle = do
          ok <- permitted w bundle
          unless ok $ do
            forM_ w.versionCheck $ \version -> do
              createDirectoryIfMissing True (takeDirectory version.passed)
              F.touch (takeDirectory version.passed </> "holds")
            exitFailure
    -- The last start condition holds an absent worker back, so that the
    -- others show whether its kubelet could start.
    when (any (absent w) op) (F.removeIfExists (startable w) >> wantedBundle w >>= admit >> exitSuccess)
    when (any blocked op) exitFailure
    -- The live generation lists it, but no deployment has retired it, as
    -- after a boot into that generation.
    leaving <- inventoryOf current >>= (`listed` w)
    when (leaving && isNothing op) $ do
      save w "retired" True
      record w "retired"
      exitFailure
    actual <- selected w
    -- Until its first successful start since the boot, the kubelet runs no
    -- Pods and takes the bundle that is due. So it does in a turn that the boot
    -- interrupted during the drain, which ends only once the kubelet runs.
    -- Later, a restart applies only what needs no turn.
    started <- doesFileExist (startedMarker name)
    let free = (isNothing op && isNothing actual) || (not started && all ((`elem` [Acquiring, Draining]) . (.stage)) op)
    target <- case (actual, w.bundle) of
      _ | free -> wantedBundle w
      (Just old, Just new) | isNothing op && old /= new -> (\ok -> if ok then w.bundle else actual) <$> interchangeable w old new
      _ -> pure actual
    admit target
    when (free || target /= actual) (select w >> report w)
  ["started", name] -> createDirectoryIfMissing False (takeDirectory (startedMarker name)) >> F.touch (startedMarker name)
  ["hold", name] -> do
    w <- local name
    op <- journal w
    when (any (absent w) op) $ do
      createDirectoryIfMissing False (takeDirectory (startable w))
      F.touch (startable w)
      exitFailure
  ["background", target, previous, name, key] -> do
    initial <- local name
    persevere initial $ \since -> locked $ do
      live <- canonicalizePath current
      if target /= live
        then pure Nothing
        else do
          w <- local name
          localWorkers <- members current
          own <- journal w
          ops <- mapM journal localWorkers
          when (all isNothing ops) (adopt w)
          actual <- selected w
          wanted <- wantedBundle w
          valid <- saved @Text w "queue"
          retired <- isRetired w
          let group = w :| []
              held = do
                let why = "queued: every API server has to run the new kubelet's version of Kubernetes first"
                said <- fmap (`API.txt` ["result"]) <$> saved @Value w "status"
                unless (said == Just (T.pack why)) (record w why)
                pure (Just why)
          case () of
            _
              | retired || (T.unpack <$> valid) /= Just key -> pure Nothing
              -- An interrupted return has selected the bundle already.
              | isJust own -> fail "Unsettled local drain"
              | actual == w.bundle -> Nothing <$ record w "ready"
              | actual == wanted -> held
              | otherwise -> do
                  check (all isNothing ops) "Unsettled local drain"
                  trySync (attempt group group previous live Nothing since) >>= \case
                    Left e -> giveWay group (displayException e) >> throwIO e
                    Right (Just why) -> pure (Just why)
                    -- An older API server can return during the drain.
                    Right Nothing -> selected w >>= \now -> if now == w.bundle then pure Nothing else held
  ["recover"] -> locked $ do
    (group, j) <- interrupted >>= maybe (fail "No interrupted worker maintenance") pure
    live <- canonicalizePath current
    either fail id (settleTurn live group j)
  ["resume"] -> resume Nothing False
  ["status"] -> do
    workers <- members current
    mapM_
      ( \w -> do
          actual <- selected w
          lastResult <- saved @Value w "status"
          op <- journal w
          retired <- isRetired w
          B.putStr (bytes (object ["worker" .= w.name, "desired" .= w.bundle, "selected" .= actual, "operation" .= op, "retired" .= retired, "status" .= lastResult]) <> "\n")
      )
      workers
  _ -> fail "Expected status or recover"
  where
    enter name action = do
      w <- local name
      retired <- isRetired w
      -- A retired worker has nothing left to prove: its Node stays closed in
      -- every generation that has it again.
      unless (retired && action == Certify) $ do
        check (isJust w.client) "Missing worker admission authority"
        Nothing <- saved @Bool w "retired"
        b <- F.optionalFile (binding w) >>= maybe (pendingAdmission "Waiting for worker identity and binding") pure
        ticket <- Ticket (b :| []) <$> nonce <*> pure "" <*> pure Nothing
        rpc (w :| []) ticket action >>= \case
          Done -> pure ()
          Busy -> pendingAdmission "Controller busy"
          Waiting why -> pendingAdmission why
          answer -> fail (show answer)
