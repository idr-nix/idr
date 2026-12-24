{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- A machine's part of a Ceph cluster: root tells the mesh the addresses of
-- the machine's monitors, the agent writes ceph.conf with the addresses of
-- all of them, and each daemon starts through `daemon`, which first makes a
-- new monitor's store or a new OSD on its device.
module IDR.Ceph.Node.Run
  ( place,
    proposeMons,
    run,
    selected,
    daemon,
    Need,
    parseNeeds,
    checkClient,
    await,
    awaitCurrent,
    unlock,
    privateStage,
    cephArguments,
    stamp,
    declaredKey,
    agreed,
    rekeyDue,
    storeKeyring,
    sealStamp,
    sealNote,
  )
where

import Control.Exception (finally)
import Control.Monad (filterM, forM_, forever, unless, void, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson (FromJSON (..), Object, Value, eitherDecodeStrict', encode, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (find)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Ceph.Command (Reply (..), answered, command, consult, output)
import IDR.Ceph.Mesh hiding (assigned)
import IDR.Ceph.Node.Settings
import IDR.Ceph.Types
import IDR.Common.File (Durability (..), Private, private, privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (ChildStderr (..), callChild, readProcessBytes)
import IDR.Common.State qualified as State
import MAlonzo.Code.IDR.Ceph.Foreign (decideDevice, decideSlot, mayReserve)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, doesPathExist, getSymbolicLinkTarget, pathIsSymbolicLink, removeFile, removePathForcibly, renameDirectory)
import System.Exit (ExitCode (..), exitFailure, exitSuccess)
import System.FilePath ((</>))
import System.IO (IOMode (..), withBinaryFile)
import System.IO.Error (catchIOError)
import System.Posix.Files (createSymbolicLink, setFileMode)
import System.Posix.Process (executeFile)
import System.Posix.Resource

-- Root's directory for proposals: on the filesystem of the mesh's, and
-- closed to others.
privateStage :: FilePath -> IO Private
privateStage directory = do
  createDirectoryIfMissing False directory
  setFileMode directory 0o700
  private directory

-- Reserves a monitor ID for the machine, when the mesh assigns them: waits
-- for the mesh to register the workload, and to store the assignment. The
-- first machines can all start at once. Only the committed owner starts the
-- pair, never the sender of a proposal on the strength of it: the daemons
-- wait for what the mesh has stored.
place :: FilePath -> Private -> IO ()
place path staged = do
  first <- readSettings path
  forM_ (control first) $ \placement -> do
    forM_ (meshTurn (lock first)) $ \turn ->
      awaiting 1 $ do
        registered <- doesFileExist ("/run/idr-mesh-agent/registered" </> turnWorkload turn)
        pure (if registered then Right () else Left "the mesh to register this instance")
    owner <- instanceName (controlInstance placement)
    existing <- doesDirectoryExist (state first </> "mon")
    member <- awaiting 1 $ do
      -- As they are now: a deployment may add an ID meanwhile.
      settings <- readSettings path
      shared <- readShared (controlStored placement)
      (revision, owners) <- case shared of
        Unset -> pure (Nothing, M.empty)
        Set r (Control cluster held) | cluster == fsid settings -> pure (Just r, held)
        _ -> fail "Invalid Ceph control assignments or different FSID"
      case M.keys (M.filter (== owner) owners) of
        [member] -> pure (Right member)
        _ -> case find (mayReserve existing . (`M.member` owners)) (declared (mons settings)) of
          Nothing
            | existing && isNothing revision -> pure (Left "the mesh to tell which monitor ID this machine has")
            | existing -> fail "No assignment for this monitor store. Restore its mesh instance name."
            | otherwise -> pure (Left "a free monitor ID, as all are reserved. Add a new ID to mons and its manager key to run another control VM")
          Just member -> do
            propose staged (controlProposal placement) revision (Control (fsid settings) (M.insert member owner owners))
            pure (Left ("the mesh to store the assignment of the monitor ID " ++ nameString member))
    logLine ("Ceph monitor and manager " ++ nameString member ++ " assigned to " ++ nameString owner)

-- Sets the address of each of the machine's monitors in the shared value,
-- unless the value has them already. What other machines have set stays,
-- also of monitors that this machine does not declare: a machine that a
-- deployment has not reached yet takes no new monitor's address away, and
-- who reads the value takes its own declared monitors from it. The mesh
-- stores a proposal only if it replaces the value that was
-- read, so machines that propose at once all get their turn. Root runs it on
-- the host, in the workload's network namespace, again and again: a workload
-- has its address only once it runs.
proposeMons :: Settings -> Private -> Address -> IO ()
proposeMons settings stage' address = do
  let m = mons settings
  unless (null (local m)) $ do
    shared <- readShared (stored m)
    let (revision, current) = case shared of
          Unset -> (Nothing, Nothing)
          Set r (Mons found) -> (Just r, Just found)
          Other r -> (Just r, Nothing)
        wanted =
          M.union
            (M.fromList [(mon, address) | mon <- local m, mon `elem` declared m])
            (maybe M.empty id current)
    unless (current == Just wanted) $ do
      logLine ("Proposing the addresses of the cluster's monitors, with " ++ unwords [nameString mon | mon <- local m, mon `elem` declared m] ++ " at " ++ T.unpack (addressText address))
      propose stage' (proposal m) revision (Mons wanted)

-- ceph.conf: the configuration's part, then the addresses, which are known
-- only here. Nothing while no monitor's address is known, or while the
-- workload has no address for its daemons.
render :: Settings -> BS.ByteString -> Mons -> Maybe Address -> Maybe BS.ByteString
render settings fixed found address
  | null hosts = Nothing
  | addresses settings && isNothing address = Nothing
  | otherwise = Just (fixed <> TE.encodeUtf8 (T.unlines (["[global]", "mon_host = " <> monHost hosts] ++ own)))
  where
    hosts = map snd (known (declared (mons settings)) found)
    own = case address of
      Just a | addresses settings -> ["public_addr = " <> addressText a, "cluster_addr = " <> addressText a]
      _ -> []

-- The agent: keeps ceph.conf current with the monitors' addresses.
run :: FilePath -> IO ()
run path = do
  written <- newIORef Nothing
  forever $ do
    settings <- readSettings path
    fixed <- BS.readFile (static settings)
    shared <- readShared (value (mons settings))
    address <- if addresses settings then ownAddress else pure Nothing
    let found = case shared of
          Set _ m -> m
          _ -> Mons M.empty
    previous <- readIORef written
    case render settings fixed found address of
      Just contents | previous /= Just (privateConfig settings, contents) -> do
        target <- privateFile (conf settings)
        write Atomic (Just (if privateConfig settings then 0o640 else 0o644)) target contents
        writeIORef written (Just (privateConfig settings, contents))
        logLine ("Wrote " ++ conf settings)
      _ -> pure ()
    pause 2

-- What a daemon starts with: its configuration's generation, and its key,
-- by its hash, so that a daemon whose key changed restarts too. A monitor
-- has the monitors' key in its store, and takes a new one when it starts.
stampOf :: Text -> Daemon -> IO BS.ByteString
-- The bootstrap key is only used for enrollment and roll checks.
stampOf generation' this | Automatic _ <- storage this = pure (TE.encodeUtf8 generation')
stampOf generation' this = case kind this of
  Mon -> pure built
  _ -> do
    held <- BS.readFile (keyring this)
    pure (built <> ":" <> BC.pack (show (hashWith SHA256 held)))
  where
    built = TE.encodeUtf8 (generation' <> M.findWithDefault "" (T.pack (daemonName this)) (sections this))

stamp :: Daemon -> IO BS.ByteString
stamp this = stampOf (generation this) this

-- Arguments of every Ceph program for this cluster.
cephArguments :: Settings -> [String]
cephArguments settings = ["-c", conf settings]

-- How a daemon waits before it starts: as `awaiting`, but for the unit's
-- end when a deployment changes what it was started with.
type Patience = forall a. Int -> IO (Either String a) -> IO a

-- The output of a command that the entity's capabilities allow once the
-- cluster has them as declared. Another refusal is a failure.
granted :: String -> Reply -> IO (Either String BS.ByteString)
granted entity reply = case answered entity reply of
  Left reason -> pure (Left reason)
  Right (ExitSuccess, shown, _) -> pure (Right shown)
  Right (ExitFailure 13, _, reason) -> pure (Left ("the cluster to give " ++ entity ++ " its capabilities: " ++ reason))
  Right (_, _, reason) -> fail ("The cluster refused " ++ entity ++ ": " ++ reason)

-- Each child closes every descriptor that could be open: few under a low
-- limit. The program that then starts gets the service's limit back.
withFewDescriptors :: IO a -> IO a
withFewDescriptors action = do
  limits <- getResourceLimit ResourceOpenFiles
  setResourceLimit ResourceOpenFiles limits {softLimit = ResourceLimit 1024}
  action `finally` setResourceLimit ResourceOpenFiles limits

lookupDaemon :: Settings -> String -> String -> Maybe Daemon
lookupDaemon settings kindName idName =
  find (\d -> T.unpack (kindText (kind d)) == kindName && nameString (localId d) == idName) (daemons settings)

-- ExecCondition skips a unit assigned to another control instance.
selected :: FilePath -> String -> String -> IO ()
selected path kindName idName = do
  found <- readDaemonSettings path
  case found of
    Right settings -> when (isNothing (lookupDaemon settings kindName idName)) exitFailure
    -- The unit `roll` starts it once the machine has its ID.
    Left reason -> logLine ("Not started before its machine has an ID, which waits for " ++ reason) >> exitFailure

-- Starts a daemon, in its place: `program` is its executable, and `built`
-- the generation that the unit with this executable is of. The unit of a
-- deployment before, started again meanwhile, so notes its own.
daemon :: FilePath -> String -> String -> String -> FilePath -> IO ()
daemon path kindName idName built program = do
  -- The unit for crash reports looks for the directory from its own start.
  readSettings path >>= \unresolved -> createDirectoryIfMissing True (state unresolved </> "crash" </> "posted")
  settings <- awaiting 1 (readDaemonSettings path)
  this <-
    maybe (fail ("No daemon " ++ kindName ++ "." ++ idName ++ " on this machine")) pure $
      lookupDaemon settings kindName idName
  let startedWith = do
        fixed <- BS.readFile (static settings)
        again <- readSettings path
        pure (fixed, generation <$> lookupDaemon again kindName idName)
  began <- startedWith
  let patiently :: Patience
      patiently seconds attempt = awaiting seconds $ do
        now' <- startedWith
        when (now' /= began) anew
        attempt
  -- With the configuration that its generation is of: the agent may not have
  -- written a deployment's ceph.conf yet.
  current <- patiently 1 $ do
    address <- ownAddress
    written <- readOptionalFile (conf settings)
    pure $ case (address, written) of
      (Nothing, _) -> Left "the workload's address on the mesh"
      (_, Nothing) -> Left ("the address of a monitor, for " ++ conf settings)
      (Just a, Just contents)
        | fst began `BS.isPrefixOf` contents,
          TE.encodeUtf8 ("\npublic_addr = " <> addressText a <> "\n") `BS.isInfixOf` contents ->
            Right a
      _ -> Left ("the current configuration and address in " ++ conf settings)
  arguments <- withFewDescriptors (prepare path settings this patiently current)
  -- What the daemon runs with, for the unit that restarts outdated ones.
  mark <- privateFile (daemonRuntime settings this </> "generation")
  stampOf (T.pack built) this >>= write Atomic (Just 0o644) mark
  executeFile program False (["-f"] ++ arguments ++ cephArguments settings) Nothing

-- Ends the unit as done, which systemd then starts with what a deployment
-- changed: a failure, even a short one, would fail that deployment.
anew :: IO a
anew = logLine "The configuration changed meanwhile: starting anew" >> exitSuccess

-- What a daemon has on the machine and in the cluster before it starts, and
-- its arguments.
prepare :: FilePath -> Settings -> Daemon -> Patience -> Address -> IO [String]
prepare path settings this patiently current = do
  let directory = daemonDirectory settings this
  createDirectoryIfMissing True (state settings </> T.unpack (kindText (kind this)))
  -- A monitor that has left the cluster's monitors stays down: started, it
  -- would join again. But for one of a map of two, which the cluster removes
  -- while both vote: it runs until the map is without it, or while the
  -- cluster does not answer, which may be for want of this monitor.
  retired <-
    if kind this == Mon && name this `notElem` declared (mons settings)
      then do
        stored <- doesDirectoryExist directory
        listed <- membersNow settings (directory </> "keyring")
        pure (not (stored && maybe True (\members' -> nameText (name this) `elem` members' && length members' == 2) listed))
      else pure False
  when retired $ do
    logLine ("mon." ++ nameString (name this) ++ " is no longer one of the cluster's monitors: not started")
    -- Its store is of a monitor that the cluster removed, and would not
    -- start again: it is kept aside, and a monitor of this name that is
    -- declared again joins with a new one.
    let directory' = state settings </> "mon" </> nameString (name this)
    kept <- doesDirectoryExist directory'
    when kept $ do
      removePathForcibly (directory' ++ ".left")
      renameDirectory directory' (directory' ++ ".left")
    -- Until it is one again: the unit then starts anew.
    let idle = do
          pause 10
          again <- readSettings path
          when (name this `notElem` declared (mons again)) idle
    idle
    anew
  let namedId = ["-i", nameString (name this)] ++ ["--run-dir=" ++ daemonRuntime settings this | isJust (control settings) && kind this `elem` [Mon, Mgr]]
      -- A daemon exits when the monitors do not know its key, or have no
      -- quorum for a few minutes.
      keyTaken = patiently 5 $ void . answered (principal this) <$> consult (as settings (principal this) (keyring this) ++ ["fsid"]) BS.empty
  case storage this of
    Automatic request -> allocateOsd settings this patiently directory request
    Numbered disk' -> prepareOsd settings this disk' directory False [] >> namedId <$ keyTaken
    NoDisk | kind this == Mon -> do
      prepareMon settings this patiently directory
      rekeyMon settings this
      namedId <$ refreshMonitor settings this patiently directory current
    NoDisk -> do
      createDirectoryIfMissing False directory
      keyTaken
      pure $ if kind this `elem` [RbdMirror, CephfsMirror] then ["--name", principal this] else namedId

-- Arguments of `ceph` as an entity, without the admin socket, which is the
-- daemon's own of that name.
as :: Settings -> String -> FilePath -> [String]
as settings entity key = cephArguments settings ++ ["--name", entity, "--keyring", key, "--admin-socket="]

-- Only a surviving quorum may change the monitor map. Never synthesize
-- a new map from the mesh view, which may be stale or partitioned.
refreshMonitor :: Settings -> Daemon -> Patience -> FilePath -> Address -> IO ()
refreshMonitor settings this patiently directory current = do
  let file = directory </> "idr-address.json"
  saved <- State.readHeld 1 parseJSON file
  case saved of
    State.Unusable reason -> fail (file ++ ": " ++ reason)
    State.Held previous | previous == current -> pure ()
    _ -> do
      case saved of
        State.Held _ -> do
          logLine ("Updating the address of " ++ daemonName this ++ " through quorum")
          let mon args = patiently 5 $ consult (as settings "mon." (directory </> "keyring") ++ ["mon"] ++ args) BS.empty >>= granted (daemonName this)
              updated = daemonRuntime settings this </> "monmap"
          _ <- mon ["set-addrs", nameString (name this), T.unpack (monHost [current])]
          -- ceph-mon binds from its local map before it can contact
          -- the others. Install the map just committed by quorum.
          _ <- mon ["getmap", "-o", updated]
          callChild "ceph-mon" (cephArguments settings ++ ["-i", nameString (name this), "--no-mon-config", "--inject-monmap", updated])
        _ -> pure ()
      privateFile file >>= \target -> write Durable (Just 0o600) target (State.encodeState 1 current)

-- A new monitor's store is made once the addresses of all declared monitors
-- are known, and ceph.conf has them: the first monitors then find each other,
-- and a later one finds the cluster, which it joins. The store appears whole
-- or not at all.
prepareMon :: Settings -> Daemon -> Patience -> FilePath -> IO ()
prepareMon settings this patiently directory = do
  made <- doesDirectoryExist directory
  unless made $ do
    let m = mons settings
    patiently 1 $ do
      shared <- readShared (value m)
      written <- readOptionalFile (conf settings)
      let found = case shared of
            Set _ addresses' -> known (declared m) addresses'
            _ -> []
          missing = filter (`notElem` map fst found) (declared m)
          whole = TE.encodeUtf8 ("mon_host = " <> monHost (map snd found) <> "\n")
      pure $
        if null missing
          then if maybe False (whole `BS.isInfixOf`) written then Right () else Left ("the monitors' addresses in " ++ conf settings)
          else Left ("the addresses of the monitors " ++ unwords (map nameString missing))
    keyring' <- maybe (fail "No keyring for a new monitor") pure (monKeyring m)
    let new = directory ++ ".new"
    removePathForcibly new
    callChild "ceph-mon" (["--mkfs", "-i", nameString (name this), "--mon-data", new, "--keyring", keyring'] ++ cephArguments settings)
    renameDirectory new directory
    logLine ("Made the store of mon." ++ nameString (name this))

-- What the device's BlueStore label says, if it has one.
label :: Disk -> FilePath -> IO Label
label disk' target = do
  (status, shown) <- readProcessBytes CloseStderr "ceph-bluestore-tool" ["show-label", "--dev", target]
  pure $ case (status, eitherDecodeStrict' shown :: Either String Value) of
    (ExitSuccess, Right found) -> case parseMaybe labels found of
      -- A label says which of the OSD's devices it is on: one of another
      -- role than the device has here is not this device's.
      Just ((Just owner, made, role) : _)
        | owner == uuid disk', (role == Just "main") == (target == block disk') -> if made == Just "ready" then Own else Unfinished
      _ -> Foreign
    -- Output that does not read as labels is no sign of a device without one.
    (ExitSuccess, Left _) -> Foreign
    _ -> Unlabelled
  where
    -- The OSD marks its label ready when its making has finished.
    labels = withObject "labels" $ \o -> mapM (withObject "label" (\l -> (,,) <$> l .:? "osd_uuid" <*> l .:? "ready" <*> l .:? "description")) (KM.elems o) :: Parser [(Maybe Text, Maybe Text, Maybe Text)]

-- Whether the device is larger than BlueStore's label on it says, by more
-- than BlueStore rounds the size down.
extended :: FilePath -> IO Bool
extended target = do
  shown <- output "ceph-bluestore-tool" ["show-label", "--dev", target]
  bytes <- output "blockdev" ["--getsize64", target]
  let sizes = withObject "labels" $ \o -> mapM (withObject "label" (.: "size")) (KM.elems o) :: Parser [Integer]
  pure $ case (eitherDecodeStrict' shown >>= parseEither sizes, BC.readInteger bytes) of
    (Right labelled, Just (actual, _)) -> any (<= actual - 1048576) labelled
    _ -> False

-- Whether the device has no signature that blkid knows.
blank :: FilePath -> IO Bool
blank target = do
  -- A device that cannot be read now is not known to hold nothing.
  start <- withBinaryFile target ReadMode (\h -> BS.hGet h 4096)
  when (BS.length start < 4096) $ fail ("Cannot read " ++ target)
  (status, _) <- readProcessBytes CloseStderr "blkid" ["--probe", "--output", "value", "--match-tag", "TYPE", "--match-tag", "PTTYPE", target]
  case status of
    ExitFailure 2 -> pure True
    ExitSuccess -> pure False
    ExitFailure _ -> fail ("Cannot probe " ++ target)

-- Persist the request before sending it. A lost reply to osd new is
-- retried with the same UUID and key. Once formatted, the disk must
-- match even if a different, blank device turns up at the same path.
allocateOsd :: Settings -> Daemon -> Patience -> FilePath -> Allocation -> IO [String]
allocateOsd settings this patiently directory request = do
  host <- instanceName workloadName
  let file = state settings </> daemonName this ++ ".json"
      runDir = daemonRuntime settings this
      path = targetDevice request
      readSlot = withObject "OSD slot" $ \o -> do
        cluster <- o .: "fsid"
        owner <- o .: "host"
        unless (cluster == fsid settings && host == owner) $ fail "OSD belongs to another cluster or mesh instance"
        (,,) <$> o .: "uuid" <*> o .: "key" <*> o .: "number"
      save u secret number = do
        target <- privateFile file
        write Durable (Just 0o600) target (State.encodeState 1 (object ["fsid" .= fsid settings, "host" .= host, "uuid" .= u, "key" .= secret, "number" .= (number :: Maybe Int)]))
      keyFile = runDir </> "keyring"
      diskFor u = Disk path Nothing Nothing u Nothing
      fresh = do
        u <- allocatedUuid . T.strip . TE.decodeUtf8 <$> BS.readFile "/proc/sys/kernel/random/uuid"
        found <- label (diskFor u) path
        clear <- case found of
          Unlabelled -> blank path
          _ -> pure False
        unless clear $ fail (path ++ " is not blank: refusing a new OSD")
        secret <- T.strip . TE.decodeUtf8 <$> output "ceph-authtool" ["--gen-print-key"]
        save u secret Nothing
        pure (u, secret, Nothing)
  (u, secret, assigned) <-
    State.readHeld 1 readSlot file >>= \case
      State.Absent -> fresh
      State.Unusable reason -> fail (file ++ ": " ++ reason)
      State.Held slot -> pure slot
  unless (isAllocated u) $ fail ("Invalid OSD UUID in " ++ file)
  number <- maybe (registerOsd settings this patiently request u secret) pure assigned
  ident <- maybe (fail "Invalid OSD number") pure (parseName (T.pack (show number)))
  when (ident `elem` reserved request) $ fail ("osd." ++ show number ++ " is also declared by number")
  let args = ["--osd-data", directory, "--keyring", keyFile, "--run-dir", runDir, "--admin-socket", runDir </> "asok"] ++ ["--crush-location=root=default,host=" ++ nameString host | meshHost request]
  privateFile keyFile >>= \target -> write Atomic (Just 0o600) target (TE.encodeUtf8 ("[osd." <> nameText ident <> "]\nkey = " <> secret <> "\n"))
  prepareOsd settings this {name = ident} (diskFor u) directory (isJust assigned) args
  when (isNothing assigned) $ save u secret (Just number)
  -- Its key reached the cluster with its number: one that the cluster no
  -- longer knows is the daemon's to fail with.
  let entity = "osd." ++ show number
  patiently 5 $
    consult (as settings entity keyFile ++ ["fsid"]) BS.empty >>= \reply -> pure $ case reply of
      UnknownKey _ -> Right ()
      _ -> void (answered entity reply)
  pure (["-i", show number] ++ args)

registerOsd :: Settings -> Daemon -> Patience -> Allocation -> Text -> Text -> IO Int
registerOsd settings this patiently request u secret = do
  let ask words' input = consult (as settings (principal this) (keyring this) ++ words') input >>= granted (principal this)
      slots = withObject "OSD map" $ \o -> do
        cluster <- o .: "fsid"
        unless (cluster == fsid settings) $ fail "Wrong cluster"
        o .: "osds" >>= mapM (withObject "OSD" (.: "osd")) :: Parser [Int]
  -- Don't race a monitor creating the numbered OSDs of a new cluster.
  patiently 5 $ do
    listed <- ask ["osd", "dump", "--format", "json"] BS.empty
    case listed of
      Left reason -> pure (Left reason)
      Right shown -> do
        ids <- either fail pure (eitherDecodeStrict' shown >>= parseEither slots)
        pure $ case filter ((`notElem` map show ids) . nameString) (reserved request) of
          [] -> Right ()
          missing -> Left ("the cluster to make its declared OSDs " ++ unwords (map nameString missing))
  let payload = BL.toStrict (encode (object ["cephx_secret" .= secret]))
  reply <- patiently 5 $ ask ["osd", "new", T.unpack u, "-i", "-"] payload
  case BC.readInt (BC.strip reply) of
    Just (n, rest) | n >= 0 && BS.null rest -> pure n
    _ -> fail ("Could not register OSD " ++ T.unpack u)

prepareOsd :: Settings -> Daemon -> Disk -> FilePath -> Bool -> [String] -> IO ()
prepareOsd settings this disk' directory commissioned extraArgs = do
  found <- label disk' (block disk')
  empty <- case found of
    Unlabelled -> blank (block disk')
    _ -> pure False
  case decideSlot commissioned found empty of
    Refuse -> fail (block disk' ++ " holds other data than osd." ++ nameString (name this) ++ ": not used")
    Adopt -> do
      createDirectoryIfMissing False directory
      primed <- doesFileExist (directory </> "type")
      unless primed $
        callChild "ceph-bluestore-tool" ["prime-osd-dir", "--dev", block disk', "--path", directory]
      link "block" (Just (block disk'))
      -- A device for the OSD's RocksDB or write-ahead log that the OSD does
      -- not have yet is attached, if it holds nothing: BlueStore moves to it
      -- what belongs there. One that holds anything else is refused.
      forM_ [("bluefs-bdev-new-db", "--bluestore-block-db-size=", db disk'), ("bluefs-bdev-new-wal", "--bluestore-block-wal-size=", wal disk')] $ \(attach', sized, declared') ->
        forM_ declared' $ \extra -> do
          held <- label disk' extra
          case held of
            Own -> pure ()
            -- BlueStore marks the main device alone as ready: a label of this
            -- OSD, for this role, is the device that the OSD has.
            Unfinished -> pure ()
            Unlabelled -> do
              clear <- blank extra
              unless clear $ fail (extra ++ " holds other data than osd." ++ nameString (name this) ++ ": not used")
              (status, bytes) <- readProcessBytes CloseStderr "blockdev" ["--getsize64", extra]
              unless (status == ExitSuccess) $ fail ("Cannot tell the size of " ++ extra)
              callChild "ceph-bluestore-tool" [attach', "--path", directory, "--dev-target", extra, sized ++ filter (`elem` ['0' .. '9']) (BC.unpack bytes)]
              logLine ("Attached " ++ extra ++ " to osd." ++ nameString (name this))
            _ -> fail (extra ++ " holds other data than osd." ++ nameString (name this) ++ ": not used")
      links
      grown <- filterM extended (block disk' : catMaybes [db disk', wal disk'])
      unless (null grown) $ do
        callChild "ceph-bluestore-tool" ["bluefs-bdev-expand", "--path", directory]
        logLine ("Extended osd." ++ nameString (name this) ++ " on " ++ unwords grown)
    Format -> do
      -- Its other devices are written too: each holds nothing, or, when the
      -- main device has this OSD's unfinished label, what that making left.
      -- A blank main device with a labelled one beside it is a replaced
      -- disk: the other is not written over.
      forM_ (catMaybes [db disk', wal disk']) $ \extra -> do
        held <- label disk' extra
        clear <- case held of
          Unlabelled -> blank extra
          _ -> pure False
        let part = case (found, held) of
              (Unfinished, Unfinished) -> Unfinished
              (_, Unlabelled) -> Unlabelled
              _ -> Foreign
        case decideDevice part clear of
          Format -> pure ()
          _ -> fail (extra ++ " holds other data than osd." ++ nameString (name this) ++ ": not used")
      -- What an earlier attempt left.
      removePathForcibly directory
      createDirectoryIfMissing False directory
      links
      callChild "ceph-osd" (["--mkfs", "-i", nameString (name this), "--osd-uuid", T.unpack (uuid disk'), "--no-mon-config"] ++ extraArgs ++ cephArguments settings)
      logLine ("Made osd." ++ nameString (name this) ++ " on " ++ block disk')
  where
    links = do
      link "block" (Just (block disk'))
      link "block.db" (db disk')
      link "block.wal" (wal disk')
    link file target = do
      let path = directory </> file
      current <- (pathIsSymbolicLink path >>= \is -> if is then Just <$> getSymbolicLinkTarget path else pure Nothing) `catchIOError` const (pure Nothing)
      unless (current == target) $ do
        removeFile path `catchIOError` const (pure ())
        mapM_ (`createSymbolicLink` path) target

-- Opens the LUKS volume of an OSD whose data is encrypted, as root before
-- the OSD starts. A volume is made only on a device that holds nothing; a
-- device with a volume that the key does not open is left as it is.
-- What a sealed OSD's volume was unlocked with: its keys, as root notes
-- them when it unlocks the volume. An OSD whose keys changed since restarts,
-- and its volume then gets the new key.
sealStamp :: Sealed -> IO BS.ByteString
sealStamp seal = do
  -- The key that opens it: the one before it tells nothing once the volume
  -- has the new one, and its leaving the configuration restarts nothing.
  key <- BS.readFile (volumeKey seal)
  pure (BC.pack (show (hashWith SHA256 key)))

unlock :: FilePath -> String -> IO ()
unlock path idName = do
  settings <- readSettings path
  this <-
    maybe (fail ("No osd." ++ idName ++ " on this machine")) pure $
      find (\d -> kind d == Osd && nameString (name d) == idName) (daemons settings)
  case disk this >>= \disk' -> (,) disk' <$> sealed disk' of
    Nothing -> pure ()
    Just (disk', seal) -> do
      limits <- getResourceLimit ResourceOpenFiles
      setResourceLimit ResourceOpenFiles limits {softLimit = ResourceLimit 1024}
      -- Noted for root alone, before the keys are used: keys that change
      -- meanwhile differ from this note, and the OSD restarts once more.
      noted <- sealStamp seal
      _ <- privateStage (stage settings)
      note <- privateFile (sealNote settings this)
      write Atomic (Just 0o600) note noted
      present <- doesPathExist (block disk')
      -- A volume that is open from another device, as from a disk that was
      -- replaced, is closed: the declared device's is opened in its place.
      opened <-
        if present
          then do
            (_, told) <- readProcessBytes CloseStderr "cryptsetup" ["status", nameString (volume seal)]
            wanted <- canonicalizePath (device disk')
            let backing = [T.unpack path' | line <- T.lines (TE.decodeUtf8Lenient told), ["device:", path'] <- [T.words line]]
            if backing == [wanted]
              then pure True
              else False <$ callChild "cryptsetup" ["close", nameString (volume seal)]
          else pure False
      (luks, _) <- readProcessBytes CloseStderr "cryptsetup" ["isLuks", device disk']
      -- A volume whose key was replaced in the configuration gets the new
      -- key in place of the one before, also while it is open.
      when (luks == ExitSuccess) $ do
        (current, _) <- readProcessBytes CloseStderr "cryptsetup" ["open", "--test-passphrase", "--key-file", volumeKey seal, device disk']
        unless (current == ExitSuccess) $ case formerKey seal of
          Just former -> do
            callChild "cryptsetup" ["luksChangeKey", "--batch-mode", "--key-file", former, device disk', volumeKey seal]
            logLine ("Replaced the key of the volume of osd." ++ idName)
          Nothing -> when opened $ logLine ("The declared key does not open the volume of osd." ++ idName ++ ", which is open: it will not open again")
      unless opened $ do
        empty <- if luks == ExitSuccess then pure False else blank (device disk')
        let open = callChild "cryptsetup" ["open", "--key-file", volumeKey seal, device disk', nameString (volume seal)]
        case decideDevice (if luks == ExitSuccess then Own else Unlabelled) empty of
          Refuse -> fail (device disk' ++ " holds other data than the volume of osd." ++ idName ++ ": not used")
          Adopt -> open
          Format -> do
            -- A copy of a BlueStore label further into the device is a sign of
            -- an OSD whose start was damaged: not written over.
            held <- label disk' (device disk')
            case held of
              Unlabelled -> pure ()
              _ -> fail (device disk' ++ " has a BlueStore label: not made into a volume for osd." ++ idName)
            callChild "cryptsetup" ["luksFormat", "--batch-mode", "--key-file", volumeKey seal, device disk']
            logLine ("Made an encrypted volume for osd." ++ idName ++ " on " ++ device disk')
            open

-- What a client's program needs of the cluster before it starts, as it would
-- fail or do without it.
data Need
  = -- The cluster takes the client's key.
    Key
  | -- An OSD is up: a RADOS gateway gives up when its pools do not serve.
    Osds
  | -- The filesystem exists: NFS-Ganesha reads its exports when it starts.
    Filesystem Text
  | -- The zone is in the current period of its realm: a gateway that starts
    -- before serves without syncing with the other zones.
    Zone String Text

-- As arguments, then `--` and the program with its own.
parseNeeds :: [String] -> Maybe ([Need], FilePath, [String])
parseNeeds words' = case words' of
  "--" : program : arguments -> Just ([], program, arguments)
  "key" : rest -> Key `and'` rest
  "osds" : rest -> Osds `and'` rest
  "filesystem" : name' : rest -> Filesystem (T.pack name') `and'` rest
  "zone" : realm : zone : rest -> Zone realm (T.pack zone) `and'` rest
  _ -> Nothing
  where
    and' need rest = (\(needs, program, arguments) -> (need : needs, program, arguments)) <$> parseNeeds rest

checkClient :: FilePath -> IO ()
checkClient file = do
  settings <- readSettings file
  shared <- readShared (value (mons settings)) :: IO (Shared Mons)
  case shared of
    Other _ -> fail "Invalid monitor map"
    _ -> pure ()

-- Runs a client's program, in this program's place, once ceph.conf is there
-- with what the service's configuration sets in it now, so that a service
-- that restarts for a setting finds it there, and the cluster has what the
-- program needs. The unit runs meanwhile: a start that waited for the
-- cluster would hold up the deployment of a machine that the cluster needs.
await :: FilePath -> FilePath -> String -> [Need] -> FilePath -> [String] -> IO ()
await static' file entity needs program arguments = do
  awaitCurrent static' file
  withFewDescriptors $ forM_ needs (awaiting 5 . met file entity)
  executeFile program False arguments Nothing

met :: FilePath -> String -> Need -> IO (Either String ())
met file entity need = case need of
  Key -> void <$> ask ["fsid"]
  Osds -> do
    reply <- ask ["osd", "stat"]
    pure $ do
      (_, shown, _) <- reply
      when (told (.: "num_up_osds") shown == Just (0 :: Int)) $ Left "an OSD to be up"
  Filesystem wanted -> do
    reply <- ask ["fs", "ls"]
    pure $ do
      (status, shown, reason) <- reply
      when (status /= ExitSuccess) $ Left ("the cluster to tell its filesystems: " ++ reason)
      let listed = fromMaybe [] (decoded shown) :: [Value]
      unless (Just wanted `elem` map (parseMaybe (withObject "filesystem" (.: "name"))) listed) $
        Left ("the filesystem " ++ T.unpack wanted)
  Zone realm wanted -> do
    outcome <- trySync (output "radosgw-admin" ["-c", file, "--name", entity, "--client-mount-timeout=20", "period", "get", "--rgw-realm", realm])
    let zones period = do
          groups <- period .: "period_map" >>= (.: "zonegroups")
          members <- mapM (.: "zones") groups
          mapM (.: "name") (concat (members :: [[Object]]))
    pure $ case outcome of
      Right shown | maybe False (wanted `elem`) (told zones shown) -> Right ()
      Right _ -> Left missing
      Left failure -> Left (missing ++ ": " ++ describe failure)
    where
      missing = "the zone " ++ T.unpack wanted ++ " in the current period of the realm " ++ realm
  where
    ask words' = answered entity <$> consult (["-c", file, "--name", entity] ++ words' ++ ["--format", "json"]) BS.empty
    decoded shown = either (const Nothing) Just (eitherDecodeStrict' shown)
    told parser shown = decoded shown >>= parseMaybe (withObject "answer" parser)

-- Returns once ceph.conf is there with what the configuration sets in it now.
awaitCurrent :: FilePath -> FilePath -> IO ()
awaitCurrent static' file = awaiting 1 $ do
  fixed <- BS.readFile static'
  written <- readOptionalFile file
  pure $ case written of
    Nothing -> Left ("the address of a monitor, for " ++ file)
    Just contents
      | fixed `BS.isPrefixOf` contents -> Right ()
      | otherwise -> Left ("the current configuration in " ++ file)

-- Where root notes the keys that it unlocked a sealed OSD's volume with.
sealNote :: Settings -> Daemon -> FilePath
sealNote settings this = stage settings </> ("volume-keys-" ++ nameString (name this))

-- The names in the cluster's monitor map, if the cluster tells them to the
-- key in a monitor's store.
membersNow :: Settings -> FilePath -> IO (Maybe [Text])
membersNow settings keyring' = do
  (status, shown, _) <- command "ceph" (cephArguments settings ++ ["--name", "mon.", "--keyring", keyring', "--connect-timeout", "20", "mon", "dump", "--format", "json"])
  pure $
    if status == ExitSuccess
      then either (const Nothing) (parseMaybe (withObject "monitor map" (\o -> o .: "mons" >>= mapM (withObject "monitor" (.: "name"))))) (eitherDecodeStrict' shown :: Either String Value)
      else Nothing

-- The monitors' key in a keyring: what its section `[mon.]` has as `key`.
monKey :: BS.ByteString -> Maybe BS.ByteString
monKey held = case dropWhile ((/= "[mon.]") . BC.strip) (BC.lines held) of
  _ : rest ->
    case [BC.strip (BC.drop 1 (BC.dropWhile (/= '=') line)) | line <- takeWhile (not . BC.isPrefixOf "[" . BC.strip) rest, "key" `BC.isPrefixOf` BC.strip line] of
      found : _ | not (BS.null found) -> Just found
      _ -> Nothing
  [] -> Nothing

-- The hash of the monitors' key that the machine has been given.
declaredKey :: Daemon -> IO (Maybe Text)
declaredKey this = fmap hashed . monKey <$> BS.readFile (keyring this)

hashed :: BS.ByteString -> Text
hashed = T.pack . show . hashWith SHA256

-- The key of the monitors that a monitor runs with, in its store.
storeKeyring :: Settings -> Daemon -> FilePath
storeKeyring settings this = state settings </> "mon" </> nameString (name this) </> "keyring"

-- Whether every declared monitor's machine has been given the key that
-- this machine has: the monitors then all take it. Read as the workload
-- sees the value, or as root does.
agreed :: (KeySettings -> FilePath) -> Settings -> Daemon -> IO Bool
agreed view settings this = do
  mine <- declaredKey this
  shared <- maybe (pure Unset) (readShared . view) (keys settings)
  pure $ case (mine, shared) of
    (Just hash, Set _ (Keys held)) -> all (\mon -> M.lookup mon held == Just hash) (declared (mons settings))
    _ -> False

-- Whether a monitor runs with another key than its machine has been given.
rekeyDue :: Settings -> Daemon -> IO Bool
rekeyDue settings this = do
  mine <- declaredKey this
  stored <- readOptionalFile (storeKeyring settings this)
  pure (isJust mine && isJust stored && fmap hashed (stored >>= monKey) /= mine)

-- A monitor takes the declared key of the monitors into its store when it
-- starts, once every monitor's machine has that key: monitors with
-- different keys do not hear each other, so they change it together, and
-- keep the one before until then.
rekeyMon :: Settings -> Daemon -> IO ()
rekeyMon settings this = do
  due <- rekeyDue settings this
  all' <- if due then agreed keysValue settings this else pure False
  when all' $ do
    held <- BS.readFile (keyring this)
    forM_ (monKey held) $ \wanted -> do
      target <- privateFile (storeKeyring settings this)
      write Durable (Just 0o600) target ("[mon.]\n\tkey = " <> wanted <> "\n\tcaps mon = \"allow *\"\n")
      logLine ("Gave mon." ++ nameString (name this) ++ " the declared key of the monitors")
