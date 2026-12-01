{-# LANGUAGE OverloadedStrings #-}

-- Root's part on a machine, beside the workload: it tells the mesh the
-- addresses of the machine's monitors, and it
-- restarts the machine's daemons that run with an older configuration or
-- package, one at a time in the whole cluster: under the cluster's lock, a
-- shared value of the mesh, and each only once Ceph says that the cluster
-- can do without it. A deployment so changes all machines at once, and the
-- cluster keeps serving.
module IDR.Ceph.Node.Roll (roll) where

import Control.Monad (forever, unless, when)
import Data.Aeson (FromJSON (..), ToJSON (..), Value, eitherDecodeStrict', object, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (sortOn)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Ceph.Command (command)
import IDR.Ceph.Mesh
import IDR.Ceph.Node.Run (agreed, cephArguments, declaredKey, privateStage, proposeMons, rekeyDue, sealNote, sealStamp, stamp, storeKeyring)
import IDR.Ceph.Node.Settings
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

-- Whether the daemon runs with another generation than the configuration's.
-- One that does not run takes the configuration when it starts.
outdated :: Settings -> Daemon -> IO Bool
outdated settings' this = do
  (active, _) <- systemctl ["is-active", "--quiet", unit this ++ ".service"]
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
  pure (active == ExitSuccess && maybe False (\stamped -> left || rekeyed || stamped /= wanted) running)

-- A command to the cluster as the daemon itself, whose key its profile
-- lets ask: nothing when it succeeds, else what Ceph says.
ceph :: Settings -> Daemon -> [String] -> IO (Maybe String)
ceph settings' this arguments = do
  -- A monitor asks with the key that it runs with.
  let held = if kind this == Mon then storeKeyring settings' this else keyring this
  (status, _, errors) <-
    command
      "ceph"
      (cephArguments settings' ++ ["--name", T.unpack (entityText (entityOf (kind this) (name this))), "--keyring", held, "--connect-timeout", "20"] ++ arguments)
  -- The last line: before it, the command warns that the daemon has its socket.
  let said = filter (not . T.null) (map T.strip (T.lines (TE.decodeUtf8Lenient errors)))
  pure (if status == ExitSuccess then Nothing else Just (T.unpack (if null said then "no answer" else last said)))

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
          (cephArguments settings' ++ ["--name", T.unpack (entityText (entityOf (kind this) (name this))), "--keyring", keyring this, "--connect-timeout", "20", "versions", "--format", "json"])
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
  Osd -> ceph settings' this ["osd", "ok-to-stop", nameString (name this)]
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

-- Starts a unit that has never run since the machine started: one that a
-- deployment added to a running service, which nothing else starts. A unit
-- that someone stopped stays stopped.
begin :: String -> IO ()
begin name = do
  (status, shown) <- systemctl ["show", "--property=ActiveState", "--property=ActiveEnterTimestampMonotonic", "--property=LoadState", name ++ ".service"]
  let properties = map (BC.break (== '=')) (BC.lines shown)
      has key expected = lookup key properties == Just (BC.cons '=' expected)
  when (status == ExitSuccess && has "LoadState" "loaded" && has "ActiveState" "inactive" && has "ActiveEnterTimestampMonotonic" "0") $ do
    logLine ("Starting " ++ name)
    () <$ systemctl ["start", "--no-block", name ++ ".service"]

roll :: FilePath -> IO ()
roll path = do
  limitDescriptors
  first <- readSettings path
  staged <- privateStage (drafts first)
  waiting <- newIORef []
  released <- newIORef Nothing
  forever $ do
    outcome <- trySync $ do
      settings' <- readSettings path
      address <- ownAddress
      case address of
        Nothing -> do
          told <- readIORef waiting
          when (told /= ["address"]) $ do
            writeIORef waiting ["address"]
            logLine "The workload has no mesh address yet"
        Just own -> do
          proposeMons settings' staged own
          mapM_ begin (map unit (daemons settings') ++ others settings')
          proposeKeys settings' staged
          -- The monitors take a new key at once, apart from the lock, when
          -- every monitor's machine has it: monitors with different keys do
          -- not hear each other, so the cluster is without its monitors
          -- for the moment in which they restart.
          mapM_ (rekey settings') [d | d <- daemons settings', kind d == Mon]
          let context = Context settings' staged (addressText own) released
          stale <- sortOn kind <$> filterOutdated settings' (daemons settings')
          if null stale
            then release context >> writeIORef waiting []
            else do
              locked <- acquire context
              when locked $ do
                -- The first that the cluster can do without. While there is
                -- none, other machines get their turn.
                answers <- upToFirst (mayStop settings') stale
                case [d | (d, Nothing) <- answers] of
                  -- The answers may have taken long: the lock is confirmed, and
                  -- renewed, right before the restart.
                  next : _ -> do
                    writeIORef waiting []
                    still <- secure context
                    when still $ restart context next
                  [] -> do
                    release context
                    told <- readIORef waiting
                    let reasons = [unit d ++ " (" ++ reason ++ ")" | (d, Just reason) <- answers]
                    when (told /= reasons) $ do
                      writeIORef waiting reasons
                      logLine ("The cluster cannot do without these now, their restarts wait: " ++ unwords reasons)
    either (logLine . ("Restarts: " ++) . describe) pure outcome
    pause 5
  where
    -- Each one's answer, up to the first that may stop.
    upToFirst _ [] = pure []
    upToFirst ask (d : rest) = ask d >>= \answer -> ((d, answer) :) <$> maybe (pure []) (const (upToFirst ask rest)) answer
    filterOutdated settings' = foldr (\d rest -> outdated settings' d >>= \o -> (if o then (d :) else id) <$> rest) (pure [])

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
  (active, _) <- systemctl ["is-active", "--quiet", unit this ++ ".service"]
  due <- if active == ExitSuccess then rekeyDue settings' this else pure False
  all' <- if due then agreed keysStored settings' this else pure False
  when all' $ do
    logLine ("Restarting " ++ unit this ++ " with the new key of the monitors")
    () <$ systemctl ["restart", unit this ++ ".service"]
