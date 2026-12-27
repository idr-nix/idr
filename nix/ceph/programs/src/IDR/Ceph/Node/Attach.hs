{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- A client service's RBD images and CephFS mounts, which root makes for it
-- on the host, in the service's network namespace: the kernel then reaches
-- the cluster as the service does.
module IDR.Ceph.Node.Attach
  ( attach,
    detach,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, finally)
import Control.Monad (filterM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), eitherDecodeStrict', object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (find, isSuffixOf)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, isNothing, listToMaybe)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Ceph.Command (output)
import IDR.Ceph.Mesh (instanceName)
import IDR.Ceph.Types
import IDR.Common.File (Durability (..), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (ChildStderr (..), callChild, limitDescriptors, readProcessBytes)
import IDR.Common.State qualified as State
import MAlonzo.Code.IDR.Ceph.Foreign (decideSlot)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getSymbolicLinkTarget, listDirectory, removeFile)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO (IOMode (..), SeekMode (AbsoluteSeek), withBinaryFile)
import System.IO.Error (catchIOError)
import System.Posix.Files (createSymbolicLink)
import System.Posix.IO (LockRequest (WriteLock), OpenFileFlags (cloexec, creat), OpenMode (ReadWrite), closeFd, defaultFileFlags, openFd, waitToSetLock)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (CreateProcess (..), StdStream (..), createProcess, getProcessExitCode, proc)
import Text.Read (readMaybe)

data Attached = Attached
  { conf :: FilePath,
    entity :: String,
    keyring :: FilePath,
    fsid :: Text,
    -- The service's network namespace, in which the kernel reaches the cluster.
    network :: FilePath,
    -- A directory of root's for this service.
    hostRuntime :: FilePath,
    -- The group of the service that reads its images' devices.
    readers :: String,
    maps :: [Mapped],
    mounts :: [Mount]
  }

-- An image or a snapshot of it, the link to its device, and where its
-- filesystem is mounted. A snapshot is only read.
data Mapped = Mapped {pool :: Name, namespace :: Maybe Name, image :: Name, snapshot :: Maybe Name, link :: FilePath, mapOptions :: [Text], filesystem :: Maybe Formatted, provision :: Maybe Provision}

data Provision = Provision {meshId :: Text, initialSize :: String, record :: FilePath}

instance FromJSON Provision where
  parseJSON = withObject "per-instance image" $ \o -> Provision <$> o .: "id" <*> o .: "size" <*> o .: "record"

data Formatted = Formatted {at :: FilePath, fsType :: Name, options :: [Text]}

-- A directory of a CephFS filesystem at a path of the host.
data Mount = Mount {path :: FilePath, fs :: Name, directory :: Text, subvolume :: Maybe Volume, mountOptions :: [Text], quota :: [(String, Integer)]}

-- A subvolume, in a group or in none.
data Volume = Volume {volumeGroup :: Maybe Name, volumeName :: Name}

instance FromJSON Volume where
  parseJSON = withObject "subvolume" $ \o -> Volume <$> o .:? "group" <*> o .: "name"

instance FromJSON Attached where
  parseJSON = withObject "attachments" $ \o -> Attached <$> o .: "conf" <*> o .: "entity" <*> o .: "keyring" <*> o .: "fsid" <*> o .: "namespace" <*> o .: "runtime" <*> o .: "group" <*> o .: "maps" <*> o .: "mounts"

instance FromJSON Mapped where
  parseJSON = withObject "map" $ \o -> Mapped <$> o .: "pool" <*> o .:? "namespace" <*> o .: "image" <*> o .:? "snapshot" <*> o .: "link" <*> o .:? "options" .!= [] <*> o .:? "mount" <*> o .:? "provision"

instance FromJSON Formatted where
  parseJSON = withObject "mount" $ \o -> Formatted <$> o .: "path" <*> o .: "fsType" <*> o .:? "options" .!= []

instance FromJSON Mount where
  parseJSON = withObject "mount" $ \o -> do
    limits <- o .:? "quota" .!= mempty
    -- The directory's quota, as CephFS's attributes name it.
    bounds <- mapM (\limit -> fmap ((,) ("ceph.quota." ++ limit)) <$> limits .:? fromString limit) ["max_bytes", "max_files"]
    Mount <$> o .: "path" <*> o .: "fs" <*> o .: "directory" <*> o .:? "subvolume" <*> o .:? "options" .!= [] <*> pure [bound | Just bound <- bounds]

-- A device that the kernel has mapped.
data Device' = Device' {deviceId :: Text, devicePool :: Text, deviceNamespace :: Text, deviceImage :: Text, deviceSnapshot :: Text, devicePath :: FilePath}

instance FromJSON Device' where
  parseJSON = withObject "device" $ \o ->
    Device' <$> o .: "id" <*> o .: "pool" <*> o .:? "namespace" .!= "" <*> o .: "name" <*> o .:? "snap" .!= "-" <*> o .: "device"

-- A program in the service's network namespace. The unit itself stays in
-- the host's namespaces: what it mounts, it mounts for the host.
inside :: Attached -> String -> [String] -> [String]
inside attached program arguments = ["--net=" ++ network attached, "--", program] ++ arguments

cluster :: Attached -> [String]
cluster attached = ["-c", conf attached, "--name", entity attached, "--keyring", keyring attached, "--client-mount-timeout=20"]

-- For what RBD asks the kernel only: no configuration file.
local :: [String]
local = ["--conf", "/dev/null"]

spec :: Mapped -> String
spec mapped = nameString (pool mapped) ++ "/" ++ maybe "" ((++ "/") . nameString) (namespace mapped) ++ nameString (image mapped) ++ maybe "" (('@' :) . nameString) (snapshot mapped)

-- Detach uses the same saved name, even when a deployment has already
-- removed the workload or changed its mesh ID.
readAttached :: FilePath -> IO Attached
readAttached settings = do
  attached <- State.readJson settings
  let resolve mapped = case provision mapped of
        Nothing -> pure mapped
        Just request -> do
          owner <- instanceName (hostRuntime attached </> "instance.json")
          let full = "idr-" <> meshId request <> "." <> nameText owner <> "." <> nameText (image mapped)
          actual <- maybe (fail "Invalid per-instance image name") pure (parseName full)
          pure mapped {image = actual}
  resolved <- mapM resolve (maps attached)
  pure attached {maps = resolved}

data Binding = Binding {imageId :: Text, commissioned :: Bool, commit :: IO ()}

-- Record an unused name before asking Ceph to create it. A lost reply
-- can then be retried. Pin the image ID before writing anything, and
-- never replace a missing image or format a commissioned one.
reserve :: Integer -> Attached -> Mapped -> Provision -> IO Binding
reserve began attached mapped request = do
  let file = record request
      target = spec mapped
      rbd args = output "nsenter" (inside attached "rbd" (cluster attached ++ args))
      readRecord = withObject "RBD reservation" $ \o -> do
        clusterId <- o .: "fsid"
        previous <- o .: "image"
        unless (clusterId == fsid attached && previous == target) $ fail "RBD reservation belongs to another cluster or instance"
        (,) <$> (o .: "id" :: Parser (Maybe Text)) <*> o .: "ready"
      save :: Maybe Text -> Bool -> IO ()
      save identifier ready = do
        dest <- privateFile file
        write Durable (Just 0o600) dest (State.encodeState 1 (object ["fsid" .= fsid attached, "image" .= target, "id" .= identifier, "ready" .= ready]))
  held <- State.readHeld 1 readRecord file
  (previous, ready) <- case held of
    State.Unusable reason -> fail (file ++ ": " ++ reason)
    State.Held (Just identifier, ready) -> pure (Just identifier, ready)
    State.Held (Nothing, True) -> fail (file ++ ": missing image ID")
    _ -> do
      listing <- patiently began $ rbd ["ls", takeDirectory target, "--format", "json"]
      names <- either fail pure (eitherDecodeStrict' listing) :: IO [Text]
      let exists = nameText (image mapped) `elem` names
      case held of
        State.Absent -> do
          when exists $ fail (target ++ " exists without its reservation " ++ file)
          save Nothing False
        _ -> pure ()
      unless exists $ void (rbd ["create", "--size", initialSize request, "--image-feature", "exclusive-lock", target])
      pure (Nothing, False)
  info <- patiently began $ rbd ["info", target, "--format", "json"]
  let identify = withObject "RBD image" $ \o -> do
        features <- o .: "features" :: Parser [Text]
        unless ("exclusive-lock" `elem` features) $ fail "RBD image lacks exclusive-lock"
        o .: "id"
  identifier <- either fail pure (eitherDecodeStrict' info >>= parseEither identify)
  case previous of
    Just expected -> unless (identifier == expected) $ fail (target ++ " has been replaced")
    Nothing -> save (Just identifier) False
  pure (Binding identifier ready (unless ready (save (Just identifier) True)))

-- The device that the kernel has mapped the image to, if any. The kernel
-- tells without the cluster, and without the service's ceph.conf, which may
-- be gone when its images are detached.
mapped' :: Attached -> Mapped -> IO (Maybe Device')
mapped' attached mapped = do
  (status, shown) <- readProcessBytes InheritStderr "rbd" (local ++ ["device", "list", "--format", "json"])
  unless (status == ExitSuccess) $ fail "rbd device list failed"
  listed <- either (fail . ("rbd device list: " ++)) pure (eitherDecodeStrict' shown) :: IO [Device']
  -- Of this cluster: another cluster's image may have the same name.
  devices <- filterM ours listed
  pure $
    find
      ( \d ->
          devicePool d == nameText (pool mapped)
            && deviceNamespace d == maybe "" nameText (namespace mapped)
            && deviceImage d == nameText (image mapped)
            && deviceSnapshot d == maybe "-" nameText (snapshot mapped)
      )
      devices
  where
    -- Whether the kernel mapped the device from this cluster.
    ours device = do
      found <- readOptionalFile (sysfs device "cluster_fsid")
      pure (fmap (T.strip . T.pack . BC.unpack) found == Just (fsid attached))

-- The unit that attaches the image's device for another service of the
-- machine: it is not stopped, and its link for the image names the device.
holder :: Attached -> Mapped -> Device' -> IO (Maybe String)
holder attached mapped device = do
  shown <- output "systemctl" ["show", "--property=Id,ActiveState,RuntimeDirectory", "*-ceph-*-attach.service"]
  let units = [M.fromList (map (T.breakOn "=") (T.lines unit)) | unit <- T.splitOn "\n\n" (TE.decodeUtf8Lenient shown)]
      others =
        [ (T.unpack (T.drop 1 name), directory)
        | unit <- units,
          Just [name, state, runtime] <- [mapM (`M.lookup` unit) ["Id", "ActiveState", "RuntimeDirectory"]],
          state `notElem` ["=inactive", "=failed"],
          let directory = "/run" </> T.unpack (T.drop 1 runtime),
          directory /= hostRuntime attached
        ]
  listToMaybe . map fst <$> filterM (holds . snd) others
  where
    -- As the other service saved it: the link of a per-instance image has the
    -- declared name, not the image's. What cannot be read does not say which
    -- images it has: any link to the device then counts. A service that is
    -- still writing the file has no links.
    holds directory =
      trySync (readAttached (directory </> "attach.json")) >>= \case
        Right theirs -> or <$> mapM (names . link) (filter ((== spec mapped) . spec) (maps theirs))
        Left _ -> names (directory </> "rbd")
    -- Whether a path, or one below it, is a link to the device.
    names path' =
      pointed path' >>= \case
        Just target -> pure (target == devicePath device)
        Nothing -> do
          below <- listDirectory path' `catchIOError` const (pure [])
          or <$> mapM (names . (path' </>)) below

pointed :: FilePath -> IO (Maybe FilePath)
pointed path' = (Just <$> getSymbolicLinkTarget path') `catchIOError` const (pure Nothing)

-- One service at a time looks for an image's device, maps or unmaps it, and
-- sets or removes its link: those that start together then find each other's.
alone :: Attached -> Mapped -> IO a -> IO a
alone attached mapped action = do
  createDirectoryIfMissing True locks
  bracket (openFd (locks </> name) ReadWrite defaultFileFlags {creat = Just 0o600, cloexec = True}) closeFd $ \fd ->
    waitToSetLock fd (WriteLock, AbsoluteSeek, 0, 0) >> action
  where
    locks = "/run/idr-rbd-locks"
    -- As long as a file's name can be: images that then share a lock only
    -- wait for each other.
    name = take 255 (T.unpack (fsid attached) ++ [if c == '/' then ':' else c | c <- ':' : spec mapped])

sysfs :: Device' -> FilePath -> FilePath
sysfs device field = "/sys/bus/rbd/devices" </> T.unpack (deviceId device) </> field

-- The type and the source of what is mounted at a path, if anything is.
mounted :: FilePath -> IO (Maybe (Text, Text))
mounted target = do
  (status, shown) <- readProcessBytes CloseStderr "findmnt" ["--noheadings", "--raw", "--output", "FSTYPE,SOURCE", "--mountpoint", target]
  pure $ case (status, T.words (T.pack (BC.unpack shown))) of
    (ExitSuccess, kind : source : _) -> Just (kind, source)
    (ExitSuccess, [kind]) -> Just (kind, "")
    _ -> Nothing

-- The type of the filesystem on a device, if blkid knows one.
probe :: FilePath -> IO (Maybe Text)
probe device = do
  (status, shown) <- readProcessBytes CloseStderr "blkid" ["--probe", "--output", "value", "--match-tag", "TYPE", "--match-tag", "PTTYPE", device]
  case status of
    ExitFailure 2 -> pure Nothing
    ExitSuccess -> pure (Just (T.strip (T.pack (BC.unpack shown))))
    ExitFailure _ -> fail ("Cannot probe " ++ device)

-- Where the service's subvolumes are looked up.
lookups :: Attached -> FilePath
lookups attached = hostRuntime attached </> "subvolume"

-- DeviceAllow accepts device paths under /dev. Keep the symlinks in
-- the client's runtime directory and expose one stable alias for systemd.
deviceAlias :: Bool -> Attached -> IO ()
deviceAlias install attached = when (any (null . filesystem) (maps attached)) $ do
  let target = hostRuntime attached </> "rbd"
      alias = "/dev" </> takeFileName (hostRuntime attached)
  current <- (Just <$> getSymbolicLinkTarget alias) `catchIOError` const (pure Nothing)
  if install
    then unless (current == Just target) (createSymbolicLink target alias)
    else when (current == Just target) (removeFile alias)

attach :: FilePath -> IO ()
attach settings = do
  -- All of it within the time that the unit has to start.
  began <- floor <$> getPOSIXTime :: IO Integer
  limitDescriptors
  attached <- readAttached settings
  -- The service starts only with what this run attached.
  removeFile (marker attached) `catchIOError` const (pure ())
  unless (null (maps attached)) $ void (readProcessBytes CloseStderr "modprobe" ["rbd"])
  unless (null (mounts attached)) $ void (readProcessBytes CloseStderr "modprobe" ["ceph"])
  forM_ (maps attached) $ \mapped -> alone attached mapped $ do
    binding <- traverse (reserve began attached mapped) (provision mapped)
    existing <- mapped' attached mapped
    other <- maybe (pure Nothing) (holder attached mapped) existing
    forM_ other $ \unit ->
      fail (spec mapped ++ " is already mapped on this machine by the unit " ++ unit ++ ". One service per machine maps an image or a snapshot: use CephFS for data that services share")
    mapping <- case existing of
      Just _ | isJust binding -> fail (spec mapped ++ " is already mapped on this machine")
      Just device -> pure device
      Nothing -> do
        -- The device's events do not reach the service's network namespace:
        -- RBD does not wait for them.
        patiently began $ bounded began "nsenter" (inside attached "rbd" (cluster attached ++ ["device", "map"] ++ ["--read-only" | isJust (snapshot mapped)] ++ ["--options", T.unpack (T.intercalate "," ("noudev" : mapOptions mapped)), spec mapped]))
        mapped' attached mapped >>= maybe (fail ("rbd mapped no device for " ++ spec mapped)) pure
    let device = devicePath mapping
    createDirectoryIfMissing True (takeDirectory (link mapped))
    removeFile (link mapped) `catchIOError` const (pure ())
    createSymbolicLink device (link mapped)
    forM_ binding $ \bound -> do
      -- The name may have changed hands between 'rbd info' and the map.
      actual <- BC.strip <$> BS.readFile (sysfs mapping "image_id")
      unless (actual == BC.pack (T.unpack (imageId bound))) $ fail (spec mapped ++ " mapped a different image")
    -- An image without a filesystem is the service's to read and write.
    when (null (filesystem mapped)) $ do
      forM_ binding commit
      -- By an access list, which stays when udev sets the device's owner and mode again.
      callChild "setfacl" ["--modify", "group:" ++ readers attached ++ (if isJust (snapshot mapped) then ":r" else ":rw"), device]
    forM_ (filesystem mapped) $ \formatted -> do
      already <- mounted (at formatted)
      case already of
        -- The image's own filesystem, as an earlier attempt left it.
        Just (_, source) | source == T.pack device -> pure ()
        Just _ -> fail (at formatted ++ " has another filesystem mounted: " ++ spec mapped ++ " is not mounted there")
        Nothing -> do
          found <- probe device
          -- A filesystem is made only on an image that holds nothing.
          let label = case found of
                Nothing -> Unlabelled
                Just kind | kind == nameText (fsType formatted) -> Own
                Just _ -> Foreign
          -- blkid finds nothing on a device that it cannot read, too: the image
          -- also reads as one that was never written.
          untouched <- if found == Nothing then unwritten device else pure False
          case decideSlot (maybe False commissioned binding) label untouched of
            Refuse -> fail (spec mapped ++ " holds other data than a " ++ nameString (fsType formatted) ++ " filesystem: not mounted")
            Adopt -> pure ()
            Format -> do
              callChild ("mkfs." ++ nameString (fsType formatted)) [device]
              logLine ("Made a " ++ nameString (fsType formatted) ++ " filesystem on " ++ spec mapped)
          forM_ binding commit
          createDirectoryIfMissing True (at formatted)
          callChild "mount" (["--types", nameString (fsType formatted)] ++ optionArguments (options formatted) ++ [device, at formatted])
  forM_ (mounts attached) $ \mount -> do
    already <- mounted (path mount)
    case already of
      Just ("ceph", _) -> pure ()
      Just _ -> fail (path mount ++ " has another filesystem mounted: " ++ nameString (fs mount) ++ " is not mounted there")
      Nothing -> do
        createDirectoryIfMissing True (path mount)
        from <- maybe (pure (T.unpack (directory mount))) (dataDirectory began attached mount) (subvolume mount)
        patiently began $ mountCeph began attached mount from (path mount)
    -- The directory's declared quota, which a client sets that may: one
    -- with `p` among its capabilities of the metadata servers.
    forM_ (quota mount) $ \(attribute, wanted) -> do
      (_, held) <- readProcessBytes CloseStderr "getfattr" ["--only-values", "--name", attribute, path mount]
      unless (BC.strip held == BC.pack (show wanted)) $ do
        callChild "setfattr" ["--name", attribute, "--value", show wanted, path mount]
        logLine ("Set " ++ attribute ++ " of " ++ path mount ++ " to " ++ show wanted)
  deviceAlias True attached
  BS.writeFile (marker attached) BS.empty
  where
    optionArguments [] = []
    optionArguments listed = ["-o", T.unpack (T.intercalate "," listed)]
    mountCeph began attached mount from target = do
      let client = drop 1 (dropWhile (/= '.') (entity attached))
          source = client ++ "@." ++ nameString (fs mount) ++ "=" ++ from
      bounded began "nsenter" (inside attached "mount.ceph" ([source, target] ++ optionArguments (("conf=" <> T.pack (conf attached)) : mountOptions mount)))
    -- A subvolume's data is in a directory of its own below the
    -- subvolume's, which Ceph names: found there, in a mount for that alone.
    dataDirectory began attached mount volume = do
      let above = "/volumes/" ++ maybe "_nogroup" nameString (volumeGroup volume) ++ "/" ++ nameString (volumeName volume)
          place = lookups attached
      createDirectoryIfMissing True place
      patiently began $ mountCeph began attached mount above place
      entries <- (listDirectory place >>= filterM (\entry -> doesDirectoryExist (place </> entry))) `finally` callChild "umount" [place]
      case filter ((== 36) . length) entries of
        [one] -> pure (above ++ "/" ++ one)
        _ -> fail ("The subvolume at " ++ above ++ " of " ++ nameString (fs mount) ++ " has no data directory of its own")
    -- A program that reaches the cluster ends with the time that attaching
    -- has: one that still waits when the unit gives up could attach after
    -- what the unit then detaches.
    bounded :: Integer -> FilePath -> [String] -> IO ()
    bounded start program arguments = do
      time <- floor <$> getPOSIXTime
      callChild "timeout" (["--kill-after=5", show (max 10 (160 - (time - start)))] ++ program : arguments)

-- The cluster may not have the client's key yet, or not yet what it
-- attaches, as while a deployment reaches the cluster's machines: tried
-- again for a good while, and never so long that an attempt outlasts
-- the time that the unit has to start, and attaches after the unit gave up.
patiently :: Integer -> IO a -> IO a
patiently start action = do
  let go first = do
        outcome <- trySync action
        time <- floor <$> getPOSIXTime
        case outcome of
          Right result -> pure result
          Left failure
            | time - start >= 100 -> fail (describe failure)
            | otherwise -> do
                when first $ logLine ("Not attached yet, trying again: " ++ describe failure)
                threadDelay 5000000
                go False
  go True

-- What `attach` made, in reverse. What the filesystems have yet to write is
-- written first, for as long as a busy image may take. A cluster that is
-- out of reach, as for a service that leaves with its access in one
-- deployment, does not take it: what does not go in that time is detached
-- from the host all the same, forced and lazily, so that nothing new reaches
-- it; what even then stays in the kernel is left there.
detach :: FilePath -> IO ()
detach settings = do
  limitDescriptors
  attached <- readAttached settings
  deviceAlias False attached
  endOthers
  start <- floor <$> getPOSIXTime
  let unmount = unmountSince start
  left <- mounted (lookups attached)
  when (left /= Nothing) $ void (unmount (lookups attached))
  forM_ (mounts attached) $ \mount -> do
    present <- mounted (path mount)
    when (fmap fst present == Just "ceph") $ void (unmount (path mount))
  forM_ (maps attached) $ \mapped -> alone attached mapped $ do
    -- A refused local collision must not unmap the other user's device, nor
    -- unmount its filesystem.
    device' <- mapped' attached mapped
    let found = devicePath <$> device'
    owned <- pointed (link mapped)
    free <- isNothing <$> maybe (pure Nothing) (holder attached mapped) device'
    let existing = if found == owned || (free && isNothing (provision mapped)) then found else Nothing
    clean <- case filesystem mapped of
      Nothing -> pure True
      Just formatted -> do
        present <- mounted (at formatted)
        -- Only the image's own filesystem.
        if maybe False (\(_, source) -> Just source == fmap T.pack existing) present then unmount (at formatted) else pure True
    forM_ (if free then existing else Nothing) $ \device -> do
      -- An image whose filesystem could not write is cut off at once: its
      -- writes fail, and nothing on the machine waits for them.
      done <- if clean then within start 30 "rbd" (local ++ ["device", "unmap", device]) else pure False
      unless done $ void (within start 10 "rbd" (local ++ ["device", "unmap", "--options", "force", device]))
    -- Also a link whose device is gone, which would still name this service
    -- as the owner of the next image on that device.
    removeFile (link mapped) `catchIOError` const (pure ())
  where
    -- Whether it went with all written.
    unmountSince start target = do
      written <- within start 120 "sync" ["--file-system", target]
      done <- if written then within start 30 "umount" [target] else pure False
      unless done $ void (within start 10 "umount" ["--force", "--lazy", target])
      pure done
    -- Whether the program succeeds within so many seconds, or within what
    -- is left of the time that all of this has: the unit's time to stop is
    -- not all spent waiting, and what is forced gets its turn for every
    -- attachment. A program that then still waits in the kernel cannot be
    -- ended, and is left behind.
    within :: Integer -> Int -> FilePath -> [String] -> IO Bool
    within start seconds program arguments = do
      time <- floor <$> getPOSIXTime
      let left = max 5 (min (fromIntegral seconds) (240 - (time - start)))
      (_, _, _, child) <- createProcess (proc program arguments) {std_in = NoStream, close_fds = True}
      let wait' :: Integer -> IO Bool
          wait' 0 = pure False
          wait' n = getProcessExitCode child >>= maybe (threadDelay 200000 >> wait' (n - 1)) (pure . (== ExitSuccess))
      wait' (left * 5)

-- The sign that all of the service's images and filesystems are attached.
marker :: Attached -> FilePath
marker attached = hostRuntime attached </> "attached"

-- What an attaching that was cut short left running in the unit, as a map
-- that still waits for the cluster, is ended before the devices are looked
-- at: it would attach after them. Only as the service's unit for attaching,
-- whose control group holds this unit's programs and no others.
endOthers :: IO ()
endOthers = do
  own <- getProcessID
  managed <- lookupEnv "INVOCATION_ID"
  place <- BC.unpack <$> BS.readFile "/proc/self/cgroup"
  case [drop 3 line | line <- lines place, take 3 line == "0::", isJust managed, "-attach.service" `isSuffixOf` line] of
    group : _ -> do
      listed <- BC.unpack <$> BS.readFile ("/sys/fs/cgroup" ++ group ++ "/cgroup.procs")
      let others = [fromIntegral pid | Just pid <- map readMaybe (lines listed) :: [Maybe Int], fromIntegral pid /= own]
      forM_ others $ \pid -> signalProcess sigKILL pid `catchIOError` const (pure ())
      unless (null others) $ threadDelay 500000
    _ -> pure ()

-- Whether the start of a device reads as zeros, as that of an image that
-- was never written does. A device that cannot be read fails.
unwritten :: FilePath -> IO Bool
unwritten device = do
  start <- withBinaryFile device ReadMode (\h -> BS.hGet h (4 * 1024 * 1024))
  pure (BS.all (== 0) start)
