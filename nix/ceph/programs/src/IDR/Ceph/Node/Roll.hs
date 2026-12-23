{-# LANGUAGE OverloadedStrings #-}

-- Root's part on a machine, beside the workload: it reserves the machine's
-- monitor ID where the mesh assigns them, tells the mesh the addresses of the
-- machine's monitors, and restarts the machine's daemons that run with an older configuration or
-- package, one at a time in the whole cluster, under the mesh turn and the
-- shared lock that older deployments use. Each restarts once Ceph says it
-- can do without it. A deployment so changes all machines at once, and the
-- cluster keeps serving, but for what it keeps no second copy of.
module IDR.Ceph.Node.Roll (roll, stopRoll) where

import Control.Monad (forM_, forever, unless, when)
import Data.Aeson (FromJSON (..), Object, ToJSON (..), Value, eitherDecodeStrict', object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (find, sortOn)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read qualified as T (decimal)
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Ceph.Command (command)
import IDR.Ceph.Mesh
import IDR.Ceph.Node.Run (agreed, cephArguments, declaredKey, place, privateStage, proposeMons, rekeyDue, sealNote, sealStamp, stamp, storeKeyring)
import IDR.Ceph.Node.Settings
import IDR.Ceph.Node.Turn qualified as Turn
import IDR.Ceph.Types
import IDR.Common.File (Private, readOptionalFile)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Revision)
import IDR.Common.Process (ChildStderr (..), limitDescriptors, readProcessBytes)
import MAlonzo.Code.IDR.Ceph.Foreign (decideLock)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

-- {"holder": <a machine's mesh address>, "until": <seconds since the epoch>}
data Holder = Holder {holder :: Text, expires :: Integer}

instance FromJSON Holder where
  parseJSON = withObject "lock" $ \o -> Holder <$> o .: "holder" <*> o .: "until"

instance ToJSON Holder where
  toJSON h = object ["holder" .= holder h, "until" .= expires h]

-- How long a machine holds the lock without renewing it, in seconds: as long
-- as a restart may take to show.
term :: Integer
term = 600

now :: IO Integer
now = floor <$> getPOSIXTime

-- `given`: the revision of the lock that this machine gave up. Until the
-- machine sees a later one, the lock that it reads there is not its own.
data Context = Context {settings :: Settings, stage' :: Private, self :: Text, given :: IORef (Maybe Revision)}

-- Whether this machine holds the lock, taking it if it is free. The mesh
-- stores one of the proposals that replace a value, so one machine wins.
acquire :: Context -> IO Bool
acquire context = do
  (revision, found) <- current context
  time <- now
  let mine = maybe False ((== self context) . holder) found
      expired = maybe True ((<= time) . expires) found
      claim = propose (stage' context) (lockProposal (lock (settings context))) revision (Holder (self context) (time + term))
  case decideLock (maybe False (const True) found) mine expired of
    Wait -> pure False
    Held -> do
      -- Renewed in the second half of its term.
      when (maybe True (\h -> expires h - time < term `div` 2) found) claim
      pure True
    Take -> do
      claim
      pause 3
      (_, after) <- current context
      later <- now
      pure (maybe False (\h -> holder h == self context && expires h > later) after)

-- Whether this machine holds the lock for a good while yet. A lock near its
-- end is renewed, and counts once the renewal shows.
secure :: Context -> IO Bool
secure context = do
  (_, found) <- current context
  time <- now
  let long = maybe False (\h -> holder h == self context && expires h - time > term `div` 2) found
  unless long $ () <$ acquire context
  pure long

release :: Context -> IO ()
release context = do
  (revision, found) <- current context
  when (maybe False (\h -> holder h == self context && expires h > 0) found) $ do
    propose (stage' context) (lockProposal (lock (settings context))) revision (Holder (self context) 0)
    writeIORef (given context) revision

current :: Context -> IO (Maybe Revision, Maybe Holder)
current context = do
  shared <- readShared (lockStored (lock (settings context)))
  released <- readIORef (given context)
  pure $ case shared of
    Unset -> (Nothing, Nothing)
    -- What this machine released is free, also while its release has not
    -- shown here yet: a claim replaces that revision, or fails.
    Set revision found
      | Just revision == released -> (Just revision, Nothing)
      | otherwise -> (Just revision, Just found)
    Other revision -> (Just revision, Nothing)

systemctl :: [String] -> IO (ExitCode, BS.ByteString)
systemctl = readProcessBytes CloseStderr "systemctl"

-- Read all three properties together. An enqueued restart can outlive the
-- roll controller or its systemctl client. The invocation tells whether the
-- old process is still the one running after a lost reply.
data UnitState = UnitState {activeState :: BS.ByteString, invocation :: Text, hasJob :: Bool} deriving (Eq)

observe :: String -> IO UnitState
observe name' = do
  (status, shown) <- systemctl ["show", "--all", "--property=ActiveState,InvocationID,Job", name' ++ ".service"]
  unless (status == ExitSuccess) $ fail ("Could not observe " ++ name')
  let fields = map (BC.break (== '=')) (BC.lines shown)
      field key = maybe (fail ("Missing " ++ BC.unpack key ++ " for " ++ name')) (pure . BC.drop 1) (lookup key fields)
  UnitState <$> field "ActiveState" <*> (TE.decodeUtf8 <$> field "InvocationID") <*> (not . BS.null <$> field "Job")

isRunning :: UnitState -> Bool
isRunning observed = activeState observed == "active" && not (T.null (invocation observed))

-- Whether the daemon runs with another generation than the configuration's.
-- One that does not run takes the configuration when it starts.
outdated :: Settings -> Daemon -> IO Bool
outdated settings' this = do
  running <- readOptionalFile (daemonRuntime settings' this </> "generation")
  wanted <- stamp this
  -- A monitor that runs although it left the cluster's monitors restarts
  -- too: it then stays down, and can leave the monitor map.
  let left = kind this == Mon && name this `notElem` declared (mons settings')
  -- A sealed OSD also when the keys of its volume changed.
  rekeyed <- case disk this >>= sealed of
    Nothing -> pure False
    Just seal -> do
      noted <- readOptionalFile (sealNote settings' this)
      now' <- sealStamp seal
      pure (maybe False (/= now') noted)
  if maybe False (\stamped -> left || rekeyed || stamped /= wanted) running
    then activeNow this
    else pure False

activeNow :: Daemon -> IO Bool
activeNow this = (== ExitSuccess) . fst <$> systemctl ["is-active", "--quiet", unit this ++ ".service"]

-- Automatic OSDs use the bootstrap principal for roll checks. Their
-- generated OSD profile lacks permission to ask ok-to-stop. The answer's
-- output, and the reason when it is no.
question :: Settings -> Daemon -> [String] -> IO (Maybe String, BS.ByteString)
question settings' this arguments = do
  -- A monitor asks with the key that it runs with.
  let held = if kind this == Mon then storeKeyring settings' this else keyring this
  (status, shown, errors) <-
    command
      "ceph"
      (cephArguments settings' ++ ["--name", principal this, "--keyring", held, "--connect-timeout", "20"] ++ arguments)
  -- The last line: before it, the command warns that the daemon has its socket.
  let said = filter (not . T.null) (map T.strip (T.lines (TE.decodeUtf8Lenient errors)))
  pure (if status == ExitSuccess then Nothing else Just (T.unpack (if null said then "no answer" else last said)), shown)

ceph :: Settings -> Daemon -> [String] -> IO (Maybe String)
ceph settings' this arguments = fst <$> question settings' this arguments

-- Whether Ceph refuses to do without an OSD only for pools that never can:
-- those that need every copy that they keep, as pools of one copy. Their
-- placement groups wait for the OSD whenever it restarts, and no time is
-- better than another. One that is not active now, or of a pool that has a
-- copy to spare but lacks it now, is worth the wait.
spareless :: Settings -> Daemon -> BS.ByteString -> IO Bool
spareless settings' this answer = case eitherDecodeStrict' answer >>= parseEither refused of
  Right (groups@(_ : _), []) -> do
    (failure, shown) <- question settings' this ["osd", "dump", "--format", "json"]
    let tight = either (const []) id (eitherDecodeStrict' shown >>= parseEither pools)
    pure (null failure && all ((`elem` map Just tight) . poolOf) groups)
  _ -> pure False
  where
    refused = withObject "ok-to-stop" $ \o -> do
      let groups field = o .:? field .!= [] :: Parser [Text]
      waited <- mapM groups ["unknown_pgs", "bad_no_pool_pgs", "bad_already_inactive"]
      (,concat waited) <$> groups "bad_become_inactive"
    pools = withObject "OSD map" $ \o -> do
      listed <- o .: "pools"
      concat <$> mapM (withObject "pool" tightest) (listed :: [Value])
    tightest :: Object -> Parser [Integer]
    tightest p = do
      (number, kept, needed) <- (,,) <$> p .: "pool" <*> p .: "size" <*> p .: "min_size"
      pure [number | kept <= (needed :: Integer)]
    -- A placement group is named <pool>.<hexadecimal number>.
    poolOf group = case T.decimal group of
      Right (number, rest) | "." `T.isPrefixOf` rest -> Just number
      _ -> Nothing

-- Ceph's order for a new release: the monitors first, then the managers, the
-- OSDs, and the metadata servers. A daemon waits while one of a kind before
-- its own runs another release than this machine's package: nothing when
-- none does, else which kind.
behind :: Settings -> Daemon -> IO (Maybe String)
behind settings' this
  | kind this == Mon = pure Nothing
  | otherwise = do
      (status, shown, _) <-
        command
          "ceph"
          (cephArguments settings' ++ ["--name", principal this, "--keyring", keyring this, "--connect-timeout", "20", "versions", "--format", "json"])
      (_, printed, _) <- command "ceph" ["--version"]
      -- The build: a daemon tells more after it than the command line does.
      let build = T.unwords . take 5 . T.words
          own = build (TE.decodeUtf8Lenient printed)
          running = either (const Nothing) Just (eitherDecodeStrict' shown) :: Maybe (M.Map Text (M.Map Text Integer))
      pure $ case (status, running) of
        (ExitSuccess, Just versions) ->
          case [kindText earlier | earlier <- [Mon, Mgr, Osd], earlier < kind this, any ((/= own) . build) (M.keys (M.findWithDefault M.empty (kindText earlier) versions))] of
            [] -> Nothing
            first : _ -> Just ("a " ++ T.unpack first ++ " of the cluster runs another release yet")
        _ -> Just "the cluster does not tell its daemons' releases"

-- Whether the cluster can do without the daemon now. Each question is asked
-- with the daemon's keyring as it is now: a daemon whose key changed so
-- restarts only once the cluster knows the new key. Managers have standbys
-- or none, and serve no data; a metadata server's standby takes over, and
-- without one no time is better than another: but one that is itself taking
-- over, from another that restarted, first ends that. Nothing when it can,
-- else Ceph's reason.
mayStop :: Settings -> Daemon -> IO (Maybe String)
mayStop settings' this = behind settings' this >>= maybe (cluster settings' this) (pure . Just)

cluster :: Settings -> Daemon -> IO (Maybe String)
cluster settings' this = case kind this of
  Mgr -> ceph settings' this ["fsid"]
  Mds -> do
    settled <- serves settings' this
    if settled then ceph settings' this ["fsid"] else pure (Just "it is taking over a filesystem")
  -- With fewer than three monitors Ceph never says that one can stop: the
  -- cluster waits for it either way, and no time is better than another.
  Mon
    | name this `elem` declared (mons settings'), length (declared (mons settings')) < 3 -> ceph settings' this ["fsid"]
    | otherwise -> ceph settings' this ["mon", "ok-to-stop", nameString (name this)]
  Osd -> do
    number <- case storage this of
      Automatic _ -> do
        raw <- BC.strip <$> BS.readFile (daemonDirectory settings' this </> "whoami")
        unless (not (BS.null raw) && BC.all (\c -> c >= '0' && c <= '9') raw) $ fail "Invalid OSD number"
        pure (BC.unpack raw)
      _ -> pure (nameString (name this))
    (refusal, answer) <- question settings' this ["osd", "ok-to-stop", number, "--format", "json"]
    alone <- if null refusal then pure False else spareless settings' this answer
    pure (if alone then Nothing else refusal)
  -- A mirror serves no data: it catches up once it runs again.
  _ -> ceph settings' this ["fsid"]

-- Whether the daemon serves again, as it says itself on its admin socket.
serves :: Settings -> Daemon -> IO Bool
serves settings' this = do
  (status, shown, _) <- command "ceph" ["--admin-daemon", daemonRuntime settings' this </> "asok", question]
  let state' = either (const Nothing) (parseMaybe (withObject "status" (.: "state"))) (eitherDecodeStrict' shown :: Either String Value) :: Maybe Text
  pure $
    -- A monitor that left the cluster's monitors stays down.
    (kind this == Mon && name this `notElem` declared (mons settings'))
      || status == ExitSuccess && case kind this of
        Mon -> state' `elem` [Just "leader", Just "peon"]
        Osd -> state' == Just "active"
        -- With the cluster as a standby, or serving a filesystem: no longer
        -- on its way to either.
        Mds -> state' `elem` [Just "up:standby", Just "up:standby-replay", Just "up:active"]
        _ -> True
  where
    question = case kind this of
      Mon -> "mon_status"
      Osd -> "status"
      Mds -> "status"
      _ -> "version"

restart :: Context -> Daemon -> IO ()
restart context this = do
  logLine ("Restarting " ++ unit this)
  (status, _) <- systemctl ["restart", unit this ++ ".service"]
  unless (status == ExitSuccess) $ logLine ("systemctl restart " ++ unit this ++ " failed")
  -- The lock stays until the daemon serves again, or for a term.
  let wait' :: Integer -> IO ()
      wait' waited = do
        back <- serves (settings context) this
        unless (back || waited >= term) $ do
          _ <- acquire context
          pause 5
          wait' (waited + 5)
  pause 5
  wait' 5

-- Resume a journaled restart. The shared lock is held on entry. It also keeps
-- older controllers out while machines in a cluster are upgraded separately
-- or rolled back. Both locks are checked after potentially slow Ceph queries.
-- Waiting uses the outer loop: it continues handling addresses, monitor key
-- agreements, and renewing the shared lock throughout a slow systemd job.
advance :: Context -> IORef [String] -> TurnSettings -> Turn.Attempt -> IO ()
advance context waiting cfg attempt = do
  let settings' = settings context
      daemonUnit = Turn.daemonUnit attempt
      finish = Turn.finish cfg attempt >> release context >> writeIORef waiting []
  observed <- observe daemonUnit
  case find ((== daemonUnit) . unit) (daemons settings') of
    -- Deletion in a newer declaration completes a pending retirement only
    -- after its process and any queued stop have finished.
    Nothing -> when (not (hasJob observed) && activeState observed `elem` ["inactive", "failed"]) finish
    Just _ | not (Turn.submitted attempt) && (not (isRunning observed) || invocation observed /= Turn.before attempt) -> finish
    Just d -> do
      held <- Turn.acquire cfg attempt
      if not held
        then do
          report waiting ["turn", daemonUnit] ("Waiting for the mesh turn to restart " ++ daemonUnit)
          release context
        else when (not (hasJob observed) && isRunning observed) $ do
          let changed = invocation observed /= Turn.before attempt
          back <- if changed then serves settings' d else pure False
          stale <- outdated settings' d
          if back || (not changed && not stale)
            then do
              same <- (== observed) <$> observe daemonUnit
              when same finish
            else when stale $ do
              refusal <- mayStop settings' d
              case refusal of
                Just reason -> do
                  -- A refusal before the old daemon stopped frees the turn
                  -- for another daemon that Ceph can do without.
                  unless changed finish
                  report waiting [daemonUnit, reason] ("Cannot restart " ++ daemonUnit ++ ": " ++ reason)
                Nothing -> do
                  Turn.markSubmitted cfg attempt
                  same <- (== observed) <$> observe daemonUnit
                  safe <- secure context
                  confirmed <- if same && safe then Turn.confirm cfg attempt else pure False
                  when confirmed $ do
                    logLine ("Restarting " ++ daemonUnit ++ " in the mesh turn")
                    -- The daemon may have been stopped by hand or another
                    -- operation may already have queued a job for it.
                    (status, _) <- systemctl ["--no-block", "--job-mode=fail", "try-restart", daemonUnit ++ ".service"]
                    unless (status == ExitSuccess) $ logLine ("Could not queue the restart of " ++ daemonUnit)

report :: IORef [String] -> [String] -> String -> IO ()
report waiting reasons message = do
  told <- readIORef waiting
  when (told /= reasons) $ writeIORef waiting reasons >> logLine message

schedule :: Context -> IORef [String] -> IO ()
schedule context waiting = do
  let settings' = settings context
      cfg = meshTurn (lock settings')
      underLock action = do
        held <- acquire context
        when held action
  pending <- pendingRestart settings'
  case pending of
    Just (t, attempt) -> underLock (advance context waiting t attempt)
    Nothing -> do
      stale <- sortOn kind <$> filterOutdated (daemons settings')
      if null stale
        then release context >> writeIORef waiting []
        else underLock $ do
          answers <- upToFirst (mayStop settings') stale
          case [d | (d, Nothing) <- answers] of
            next : _ ->
              case cfg of
                Nothing -> do
                  -- A running controller can see the previous release's
                  -- node.json while a rollback replaces its unit.
                  safe <- secure context
                  when safe $ restart context next
                Just t -> do
                  observed <- observe (unit next)
                  when (isRunning observed && not (hasJob observed)) $ do
                    attempt <- Turn.begin t (unit next) (invocation observed)
                    advance context waiting t attempt
            [] -> do
              release context
              let reasons = [unit d ++ " (" ++ reason ++ ")" | (d, Just reason) <- answers]
              report waiting reasons ("The cluster cannot do without these now, their restarts wait: " ++ unwords reasons)
  where
    -- Each one's answer, up to the first that may stop.
    upToFirst _ [] = pure []
    upToFirst ask (d : rest) = ask d >>= \answer -> ((d, answer) :) <$> maybe (pure []) (const (upToFirst ask rest)) answer
    filterOutdated = foldr (\d rest -> outdated (settings context) d >>= \o -> (if o then (d :) else id) <$> rest) (pure [])

pendingRestart :: Settings -> IO (Maybe (TurnSettings, Turn.Attempt))
pendingRestart settings' = case meshTurn (lock settings') of
  Nothing -> pure Nothing
  Just cfg -> fmap ((cfg,) <$>) (Turn.pending cfg)

-- The controller can stop while the daemon and the mesh agent stay up.
-- Release a turn that has not disrupted anything, or whose replacement
-- already serves. Keep the journal so a new controller reconciles exactly
-- this operation. An unresolved restart still reserves its turn.
stopRoll :: FilePath -> IO ()
stopRoll path = do
  -- Without a restart to resume, a machine may have no ID to resolve yet.
  pending <- readSettings path >>= pendingRestart
  case pending of
    Nothing -> pure ()
    Just (cfg, attempt) -> do
      settings' <- readHostSettings path >>= either fail pure
      let name' = Turn.daemonUnit attempt
      observed <- observe name'
      safe <- case find ((== name') . unit) (daemons settings') of
        _ | not (Turn.submitted attempt) -> pure True
        _ | hasJob observed -> pure False
        _ | invocation observed == Turn.before attempt -> pure True
        Nothing -> pure (activeState observed `elem` ["inactive", "failed"])
        Just d -> if isRunning observed then serves settings' d else pure False
      when safe $ do
        same <- (== observed) <$> observe name'
        when same $ Turn.release cfg attempt

-- Starts a unit that has never run since the machine started: one that a
-- deployment added to a running service, which nothing else starts. A unit
-- that someone stopped stays stopped.
begin :: [String] -> IO ()
begin [] = pure ()
begin names = do
  let units = map (++ ".service") names
  (status, shown) <- systemctl (["show", "--all", "--property=Id,ActiveState,ActiveEnterTimestampMonotonic,LoadState", "--"] ++ units)
  -- During a switch a removed unit can make the whole query fail.
  if status /= ExitSuccess
    then when (length names > 1) (mapM_ (begin . pure) names)
    else forM_ (blocks (BC.lines shown)) $ \rows -> do
      let properties = map (BC.break (== '=')) rows
          has key expected = lookup key properties == Just (BC.cons '=' expected)
      forM_ (lookup "Id" properties) $ \ident -> do
        let name = BC.unpack (BC.drop 1 ident)
        when (elem name units && has "LoadState" "loaded" && has "ActiveState" "inactive" && has "ActiveEnterTimestampMonotonic" "0") $ do
          logLine ("Starting " ++ name)
          () <$ systemctl ["start", "--no-block", name]
  where
    blocks [] = []
    blocks rows = let (fields, rest) = break BS.null rows in fields : blocks (drop 1 rest)

roll :: FilePath -> IO ()
roll path = do
  limitDescriptors
  first <- readSettings path
  staged <- privateStage (drafts first)
  place path staged
  waiting <- newIORef []
  released <- newIORef Nothing
  forever $ do
    outcome <- trySync $ do
      settings' <- readHostSettings path >>= either fail pure
      address <- ownAddress
      case address of
        Nothing -> do
          told <- readIORef waiting
          when (told /= ["address"]) $ do
            writeIORef waiting ["address"]
            logLine "The workload has no mesh address yet"
        Just own -> do
          proposeMons settings' staged own
          begin (map unit (daemons settings') ++ others settings')
          proposeKeys settings' staged
          -- The monitors take a new key at once, apart from the lock, when
          -- every monitor's machine has it: monitors with different keys do
          -- not hear each other, so the cluster is without its monitors
          -- for the moment in which they restart.
          mapM_ (rekey settings') [d | d <- daemons settings', kind d == Mon]
          -- After rollback an older controller will wait for an in-flight
          -- restart's term instead of assuming it owns this controller's lock.
          let owner = case meshTurn (lock settings') of
                Nothing -> addressText own
                Just _ -> "mesh-turn/" <> addressText own
          schedule (Context settings' staged owner released) waiting
    either (logLine . ("Restarts: " ++) . describe) pure outcome
    pause 5

-- Tells the cluster's machines which key of the monitors this machine has
-- been given, for each of its monitors, in a value that the mesh shares.
proposeKeys :: Settings -> Private -> IO ()
proposeKeys settings' staged = case keys settings' of
  Nothing -> pure ()
  Just shared' -> do
    let wanted' = declared (mons settings')
    mine <- mapM (\d -> fmap ((,) (name d)) <$> declaredKey d) [d | d <- daemons settings', kind d == Mon, name d `elem` wanted']
    shared <- readShared (keysStored shared')
    let (revision, found) = case shared of
          Unset -> (Nothing, Nothing)
          Set r (Keys held) -> (Just r, Just held)
          Other r -> (Just r, Nothing)
        own = M.fromList [entry | Just entry <- mine]
        -- What other machines told stays: a machine with an older list of
        -- monitors would tell its own again.
        wanted = M.union own (maybe M.empty id found)
    unless (M.null own || found == Just wanted) $ do
      logLine ("Telling the cluster's machines which key of the monitors " ++ unwords [nameString mon | mon <- M.keys own] ++ " has been given")
      propose staged (keysProposal shared') revision (Keys wanted)

-- Restarts a running monitor that has another key of the monitors than the
-- declared one, once every monitor's machine has the declared one: the
-- monitor takes it when it starts.
rekey :: Settings -> Daemon -> IO ()
rekey settings' this = do
  due <- rekeyDue settings' this
  all' <- if due then agreed keysStored settings' this else pure False
  active <- if all' then activeNow this else pure False
  when active $ do
    logLine ("Restarting " ++ unit this ++ " with the new key of the monitors")
    () <$ systemctl ["restart", unit this ++ ".service"]
