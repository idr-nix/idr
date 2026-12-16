-- The volumes that the chart's node plugin staged for a worker with
-- isolation = "host", for the drain and the machine's collector. The kernel
-- shows the CephX client of each, and its PersistentVolume names the Secret
-- with the client to use.
module Host (Settings, enter, outdated, unused) where

import Api (at, secretFields, txt)
import Control.Exception (SomeException)
import Control.Monad (forM, forM_, when)
import Data.Aeson (FromJSON, Value (Array, Null, Number, String), decodeStrict', eitherDecodeFileStrict')
import Data.Bits (complement, shiftR, (.&.), (.|.))
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (toList)
import Data.List (stripPrefix)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, isNothing, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Word (Word64)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, trySync)
import IDR.Common.Process (limitDescriptors, readChild)
import IDR.Kubernetes.Client (Body (None), Client, Endpoint (..), list, newClient, request)
import Keys (Ceph)
import Keys qualified
import Metrics (outdatedVolume, outdatedVolumes)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.FilePath (splitDirectories, takeDirectory, takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import System.Posix.Files (getFileStatus, isBlockDevice, specialDeviceID)
import System.Posix.IO (OpenMode (ReadOnly), defaultFileFlags, openFd)
import System.Posix.Process (executeFile)
import Types (component)
import Volumes (digestOf)

data Settings = Settings
  { driver :: Text,
    -- Kubelet's unit, and its directory in kubelet's view.
    kubelet :: String,
    root, identityFile :: FilePath,
    -- Kubelet's API connection: the URL without a path, the path below
    -- which the API is served, how to verify it, and kubelet's credential.
    server, prefix :: Text,
    tlsServerName :: Maybe Text,
    caFile, certFile, keyFile :: FilePath,
    nsenter :: FilePath,
    -- For the collector, in the caller's mount namespace.
    metrics :: FilePath,
    ceph :: Ceph
  }
  deriving (Generic, FromJSON)

-- Kubelet's mount namespace holds the staged volumes and its files, and its
-- network namespace reaches the API. Open namespaces outlive a restart of
-- kubelet meanwhile. The metrics' directory goes along as a descriptor, since
-- its path means another place there.
enter :: FilePath -> Settings -> IO ()
enter file settings = do
  limitDescriptors
  found <- words <$> readChild "systemctl" ["show", "--property=MainPID", "--value", "--", settings.kubelet]
  opened <- case found of
    [pid] | pid /= "0" -> trySync (mapM (\kind -> openFd ("/proc" </> pid </> "ns" </> kind) ReadOnly defaultFileFlags) ["mnt", "net"])
    _ -> pure (Right [])
  case opened of
    Right [mnt, net] -> do
      self <- getExecutablePath
      directory <- trySync $ do
        createDirectoryIfMissing True (takeDirectory settings.metrics)
        openFd (takeDirectory settings.metrics) ReadOnly defaultFileFlags
      metrics <- either (\e -> [] <$ unreported e) (\fd -> pure [descriptor fd </> takeFileName settings.metrics]) directory
      executeFile settings.nsenter False (["--mount=" ++ descriptor mnt, "--net=" ++ descriptor net, "--", self, "outdated-kubelet", file] ++ metrics) Nothing
    _ -> unknown "Kubelet is not running"
  where
    descriptor fd = "/proc/self/fd/" ++ show (fromIntegral fd :: Int)

-- Prints the PersistentVolumes whose staged client differs from the one that
-- their Secret names, leaving out shared raw devices unless only guest
-- launchers use them. Exit status 75 while any volume cannot be compared: kubelet
-- keeps a volume's PersistentVolume only with its Pods, and the Node may read
-- the objects only while a Pod uses them. A volume without Pods is about to be
-- unstaged. Also 75 while Ceph does not accept what the Secret of a printed
-- volume holds.
--
-- The metrics name every volume that differs, whatever the exit status. They
-- stay as they are while the API server does not answer.
outdated :: Maybe FilePath -> Settings -> IO ()
outdated metrics settings = do
  table <- mapMaybe mountOf . T.lines . T.decodeUtf8Lenient <$> B.readFile "/proc/self/mountinfo"
  volumes <- published settings
  stages <- catMaybes <$> mapM (staged settings volumes) table
  if null stages then report metrics [] [] else replacedOf metrics settings stages

replacedOf :: Maybe FilePath -> Settings -> [Stage] -> IO ()
replacedOf metrics settings stages = do
  client <-
    trySync (newClient Endpoint {server = settings.server, tlsServerName = settings.tlsServerName, caFile = settings.caFile, certFile = settings.certFile, keyFile = settings.keyFile})
      >>= either (unknown . ("No API client: " ++) . describe) pure
  let get path =
        trySync (request client "GET" (settings.prefix <> path) [] None) >>= \case
          Right (200, v) -> pure (Right v)
          Right (404, _) -> pure (Left ("The API server cannot find " ++ T.unpack path))
          -- What the Node may not read, as once no Pod uses the volume.
          Right (403, _) -> pure (Left ("The API server refuses " ++ T.unpack path))
          Right (n, _) -> unknown ("The API server answered " ++ show n ++ " for " ++ T.unpack path)
          Left e -> unknown ("No answer from the API server for " ++ T.unpack path ++ ": " ++ describe e)
      names = nubOrd [v | Stage {volume = Just v} <- stages, component v]
  volumes <- forM names $ \name -> (name,) <$> get ("/api/v1/persistentvolumes/" <> name)
  let refs = [(name, (ref, txt pv ["spec", "csi", "volumeAttributes", "clusterID"])) | (name, Right pv) <- volumes, Just ref <- [stageSecret settings pv]]
  secrets <- forM (nubOrd (map (fst . snd) refs)) $ \ref@(namespace, name) ->
    (ref,) <$> get ("/api/v1/namespaces/" <> namespace <> "/secrets/" <> name)
  let secretOf ref = lookup ref secrets >>= either (const Nothing) Just
      refused = [(name, why) | (name, Left why) <- volumes] ++ [(name, why) | (name, (ref, _)) <- refs, Just (Left why) <- [lookup ref secrets]]
      stale =
        nubOrd
          [ (name, (ref, cluster))
          | stage@Stage {volume = Just name} <- stages,
            Just (ref, cluster) <- [lookup name refs],
            Just wanted <- [secretOf ref >>= userOf],
            wanted /= stage.client
          ]
      shared =
        [ (name, (txt pv ["spec", "claimRef", "namespace"], txt pv ["spec", "claimRef", "name"]))
        | Stage {volume = Just name, raw = True} <- stages,
          name `elem` map fst stale,
          Just (Right pv) <- [lookup name volumes],
          not (exclusive pv)
        ]
      exclusive pv = case at pv ["spec", "accessModes"] of
        Array found -> not (null found) && all (`elem` [String "ReadWriteOnce", String "ReadWriteOncePod"]) found
        _ -> False
  report metrics (map fst stale) (map fst refused)
  when (any (isNothing . (.volume)) stages) $ unknown "A staged volume has no Pod on the worker"
  forM_ refused (unknown . snd)
  skipped <- manual settings client shared
  let moving = filter ((`notElem` skipped) . fst) stale
  forM_ (nubOrd (map snd moving)) $ \(ref@(namespace, name), cluster) ->
    Keys.verify settings.ceph cluster (maybe [] Keys.clients (secretOf ref >>= secretFields)) >>= \case
      Right () -> pure ()
      Left why -> unknown ("Ceph has not accepted the new CephX key in the Secret " ++ T.unpack (namespace <> "/" <> name) ++ " for the cluster " ++ T.unpack cluster ++ ": " ++ why)
  mapM_ (T.putStrLn . fst) moving

-- A shared raw device can move by live migration. Any other user would
-- refuse the whole turn. The label only proposes a move: the drain checks
-- the owners, migration policy and destination itself. A disappearing Pod
-- must not look like a released device while its staging mount is still here.
manual :: Settings -> Client -> [(Text, (Text, Text))] -> IO [Text]
manual _ _ [] = pure []
manual settings client shared = do
  identity <- eitherDecodeFileStrict' settings.identityFile >>= either unknown pure
  let node = txt identity ["nodeName"]
  when (at identity ["version"] /= Number 1 || not (component node)) $ unknown "Missing worker identity"
  (_, pods) <- trySync (list client (settings.prefix <> "/api/v1/pods") [("fieldSelector", "spec.nodeName=" <> node)]) >>= either (unknown . describe) pure
  let claimName p v
        | at v ["ephemeral"] /= Null = txt p ["metadata", "name"] <> "-" <> txt v ["name"]
        | otherwise = txt v ["persistentVolumeClaim", "claimName"]
      users =
        M.fromListWith
          (&&)
          [ ((txt p ["metadata", "namespace"], claim), txt p ["metadata", "labels", "kubevirt.io"] == "virt-launcher")
          | p <- pods,
            Array volumes <- [at p ["spec", "volumes"]],
            v <- toList volumes,
            let claim = claimName p v,
            claim /= ""
          ]
  fmap concat $ forM shared $ \(name, claim) -> case M.lookup claim users of
    Nothing -> unknown ("No Pod on the worker uses " ++ T.unpack name)
    Just launchers -> pure [name | not launchers]

-- Names the volumes for the collector. One that could not be compared stays
-- named if it was. The drain's answer does not depend on the file.
report :: Maybe FilePath -> [Text] -> [Text] -> IO ()
report metrics found refused = forM_ metrics $ \path -> do
  result <- trySync $ do
    before <- maybe [] BC.lines <$> readOptionalFile path
    let kept = [name | name <- refused, BC.pack (outdatedVolume name) `elem` before]
    file <- privateFile path
    write Atomic (Just 0o600) file (BC.pack (unlines (outdatedVolumes (nubOrd (found ++ kept)))))
  either unreported pure result

unreported :: SomeException -> IO ()
unreported e = hPutStrLn stderr ("Cannot write the metrics: " ++ describe e)

unknown :: String -> IO a
unknown reason = hPutStrLn stderr reason >> exitWith (ExitFailure 75)

data Mount = Mount {point :: FilePath, fstype :: Text, source :: FilePath, options :: [Text]}

-- Paths with escaped characters are none of kubelet's staging paths.
mountOf :: Text -> Maybe Mount
mountOf line = case T.words line of
  _ : _ : _ : _ : point : _ : rest
    | (_, "-" : fstype : source : super : _) <- break (== "-") rest ->
        Just Mount {point = T.unpack point, fstype, source = T.unpack source, options = T.splitOn "," super}
  _ -> Nothing

-- Kubelet's record of a volume, absent while it is not written in full.
data Published = Published {specVolID, volumeHandle, driverName :: Text} deriving (Generic, FromJSON)

recordAt :: FilePath -> IO (Maybe Published)
recordAt file = (>>= decodeStrict') <$> readOptionalFile file

-- The PersistentVolumes of the Pods' volumes, by the digest of the handle
-- that names their staging directory.
published :: Settings -> IO (M.Map Text Text)
published settings = do
  let pods = settings.root </> "pods"
  uids <- listIfPresent pods
  found <- forM uids $ \uid -> do
    let csi = pods </> uid </> "volumes/kubernetes.io~csi"
    names <- listIfPresent csi
    forM names $ \name -> do
      record <- recordAt (csi </> name </> "vol_data.json")
      pure [(digestOf v.volumeHandle, v.specVolID) | Just v <- [record], v.driverName == settings.driver]
  pure (M.fromList (concat (concat found)))

-- A staged volume, with its PersistentVolume if known, the client that the
-- kernel uses for it, and whether it is a raw block volume.
data Stage = Stage {volume :: Maybe Text, client :: Text, raw :: Bool}

-- The volume of the driver that a mount stages. Volumes of other clients than
-- the kernel's are left out.
staged :: Settings -> M.Map Text Text -> Mount -> IO (Maybe Stage)
staged settings volumes mount =
  case stripPrefix (splitDirectories plugins) (splitDirectories mount.point) of
    Just [d, digest, "globalmount"]
      | d == driver, mount.fstype == "ceph" -> pure (filesystem digest <$> clientName mount.options)
    Just [d, digest, "globalmount", _]
      | d == driver -> fmap (filesystem digest) <$> deviceOf mount.source
    -- The node plugin binds the device's node here, so the mount's source is
    -- the filesystem of /dev.
    Just ["volumeDevices", "staging", name, _handle] -> do
      record <- recordAt (plugins </> "volumeDevices" </> name </> "data/vol_data.json")
      if fmap (.driverName) record == Just settings.driver
        then fmap (\client -> Stage {volume = Just (T.pack name), client, raw = True}) <$> deviceOf mount.point
        else pure Nothing
    _ -> pure Nothing
  where
    plugins = settings.root </> "plugins/kubernetes.io/csi"
    driver = T.unpack settings.driver
    filesystem digest client = Stage {volume = M.lookup (T.pack digest) volumes, client, raw = False}

-- The client of a kernel RBD device, also below a device mapper target.
deviceOf :: FilePath -> IO (Maybe Text)
deviceOf path =
  trySync (getFileStatus path) >>= \case
    Right st | isBlockDevice st -> do
      let sysfs = "/sys/dev/block" </> numbers (fromIntegral (specialDeviceID st))
      direct <- readOptionalFile (sysfs </> "device/config_info")
      below <- listIfPresent (sysfs </> "slaves")
      case (direct, below) of
        (Just info, _) -> pure (clientOf info)
        (Nothing, [one]) -> (>>= clientOf) <$> readOptionalFile (sysfs </> "slaves" </> one </> "device/config_info")
        _ -> pure Nothing
    _ -> pure Nothing

clientOf :: B.ByteString -> Maybe Text
clientOf info = case T.words (T.decodeUtf8Lenient info) of
  _ : given : _ -> clientName (T.splitOn "," given)
  _ -> Nothing

clientName :: [Text] -> Maybe Text
clientName = listToMaybe . mapMaybe (T.stripPrefix "name=")

-- CI asks before replacing a key. Check the kernel now, including volumes
-- that the drain cannot move. RBD mappings belong to the machine. CephFS
-- mounts live with the worker's kubelet or the driver on its host.
unused :: String -> [String] -> IO ()
unused unit clients = do
  case unit of
    "rbd" -> do
      let devices = "/sys/bus/rbd/devices"
      names <- listDirectory devices
      forM_ names $ \name -> do
        info <- B.readFile (devices </> name </> "config_info")
        check ("RBD device " ++ name) (clientOf info)
    _ -> do
      let running = words <$> readChild "systemctl" ["show", "--property=MainPID", "--value", "--", unit]
      running >>= \case
        [pid] | pid /= "0" -> do
          table <- T.lines . T.decodeUtf8Lenient <$> B.readFile ("/proc" </> pid </> "mountinfo")
          when (null table) $ unknown ("No mounts for " ++ unit)
          forM_ table $ \line -> case mountOf line of
            Just m | m.fstype == "ceph" -> check m.point (clientName m.options)
            Just _ -> pure ()
            Nothing -> unknown ("Cannot read the mounts of " ++ unit)
          after <- running
          when (after /= [pid]) $ unknown (unit ++ " restarted")
        _ -> unknown (unit ++ " is not running")
  where
    check path (Just client)
      | not (T.null client) =
          when (T.unpack client `elem` clients) $ unknown (path ++ " still uses " ++ T.unpack client)
    check path _ = unknown ("Cannot identify the CephX client of " ++ path)

-- A device number as major:minor, after glibc's encoding.
numbers :: Word64 -> String
numbers n = show ((n `shiftR` 8) .&. 0xfff .|. (n `shiftR` 32) .&. complement 0xfff) ++ ":" ++ show (n .&. 0xff .|. (n `shiftR` 12) .&. complement 0xff)

-- The Secret that a PersistentVolume of the driver is staged from.
stageSecret :: Settings -> Value -> Maybe (Text, Text)
stageSecret settings pv = case (txt pv (reference ++ ["namespace"]), txt pv (reference ++ ["name"])) of
  (namespace, name) | txt pv ["spec", "csi", "driver"] == settings.driver && component namespace && component name -> Just (namespace, name)
  _ -> Nothing
  where
    reference = ["spec", "csi", "nodeStageSecretRef"]

-- The client that Ceph CSI takes from a stage Secret.
userOf :: Value -> Maybe Text
userOf secret =
  listToMaybe
    [ T.decodeUtf8Lenient decoded
    | key <- ["userID", "adminID"],
      String encoded <- [at secret ["data", key]],
      Right decoded <- [B64.decode (T.encodeUtf8 encoded)]
    ]
