-- Which RBD image a caller may have a loop device for.
module Volume
  ( Verified,
    path,
    number,
    summary,
    verify,
  )
where

import Control.Monad (unless, when)
import Data.Aeson (FromJSON, eitherDecodeStrict)
import Data.ByteString.Char8 qualified as B
import Data.Char (isAsciiLower, isDigit)
import Data.List (intercalate)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word64)
import GHC.Generics (Generic)
import IDR.Common.File (readOptionalFile)
import Linux (Peer, diskSequence, peerPath)
import System.FilePath (joinPath, splitDirectories, (</>))
import System.Posix.Files
import System.Posix.Types (DeviceID, Fd)

-- Only verify makes one. The descriptor then refers to the image that this
-- worker's kubelet and Ceph CSI published for the Pod.
data Verified = Verified FilePath Word64 String

path :: Verified -> FilePath
path (Verified value _ _) = value

number :: Verified -> Word64
number (Verified _ value _) = value

summary :: Verified -> String
summary (Verified _ _ value) = value

-- Written by kubelet for each CSI volume.
data Volume = Volume
  { specVolID :: FilePath,
    volumeHandle :: FilePath,
    driverName :: Text
  }
  deriving (Generic, FromJSON)

-- Ceph CSI's stash beside a staged volume.
data Staged = Staged
  { pool :: Text,
    radosNamespace :: Text,
    image :: Text,
    encrypted :: Bool,
    -- Mapped through NBD.
    accessType :: Bool,
    device :: FilePath
  }
  deriving (Generic, FromJSON)

require :: String -> Bool -> IO ()
require message ok = unless ok (fail message)

verify :: FilePath -> [Text] -> Peer -> Fd -> IO Verified
verify root drivers peer fd = do
  target <- readSymbolicLink ("/proc/self/fd" </> show fd)
  let devices = root </> "plugins/kubernetes.io/csi/volumeDevices"
  (volume, pod) <- case splitDirectories <$> Just target of
    Just parts
      | (base, [volume, "dev", pod]) <- splitAt (length (splitDirectories devices)) parts,
        joinPath base == devices,
        name volume,
        all (\c -> isDigit c || c `elem` ("abcdef-" :: String)) pod ->
          pure (volume, pod)
    _ -> fail ("Not a block volume of this worker: " ++ target)
  st <- getFdStatus fd
  require "Not a block device" (isBlockDevice st)
  let device = specialDeviceID st
      view = peerPath peer . ("root" ++)
      record :: (FromJSON a) => FilePath -> IO a
      record file =
        readOptionalFile (view file) >>= \case
          Nothing -> fail ("Missing " ++ file)
          Just text -> either (\e -> fail ("Invalid " ++ file ++ ": " ++ e)) pure (eitherDecodeStrict text)

  -- The open descriptor keeps the image mapped while its identity is read,
  -- except for a forced unmap. The disk sequence rules that out.
  (disk, kernel) <- mapped device
  before <- diskSequence fd
  current <- B.readFile (sysfs device </> "diskseq")
  require "The device number now belongs to another disk" (B.strip current == B.pack (show before))

  recorded :: Volume <- record (devices </> volume </> "data/vol_data.json")
  require "Volume of another CSI driver" (recorded.specVolID == volume && recorded.driverName `elem` drivers)
  require "Unsupported volume handle" (notElem '/' recorded.volumeHandle && recorded.volumeHandle `notElem` ["", ".", ".."])
  staged :: Staged <- record (devices </> "staging" </> volume </> "image-meta.json")
  when (staged.encrypted || staged.accessType) (fail "Raw block volumes need an unencrypted image of the kernel RBD client")
  require ("The kernel maps " ++ disk ++ " from another image than Ceph CSI staged") $
    staged.device == "/dev" </> disk
      && kernel == map T.unpack [staged.pool, staged.radosNamespace, staged.image] ++ ["-"]
  -- Bind mounts made by the node plugin. A stale one differs in its device.
  same device (view (devices </> "staging" </> volume </> recorded.volumeHandle)) "staged"
  same device (view (devices </> "publish" </> volume </> pod)) "published"
  pure . Verified target (fromIntegral device) $
    unwords ["volume=" ++ volume, "pod=" ++ pod, "image=" ++ intercalate "/" (filter (not . null) (init kernel)), "disk=" ++ disk]
  where
    name value = value `notElem` ["", ".", "..", "staging", "publish"] && all (\c -> isAsciiLower c || isDigit c || c `elem` (".-" :: String)) value

same :: DeviceID -> FilePath -> String -> IO ()
same device file what = do
  st <- getSymbolicLinkStatus file
  require ("The device is not the one " ++ what ++ " for this volume") (isBlockDevice st && specialDeviceID st == device)

sysfs :: DeviceID -> FilePath
sysfs device = "/sys/dev/block" </> show (device `div` 256 `mod` 4096) ++ ":" ++ show (device `mod` 256 + (device `div` 1048576 `mod` 4096) * 256)

-- A whole disk of the kernel's RBD client and its pool, namespace, image
-- and snapshot.
mapped :: DeviceID -> IO (FilePath, [String])
mapped device = do
  link <- readSymbolicLink (sysfs device)
  case splitDirectories link of
    ["..", "..", "devices", "rbd", entry, "block", disk]
      | all isDigit entry && disk == "rbd" ++ entry -> do
          values <- mapM (\key -> T.unpack . TE.decodeUtf8Lenient . B.strip <$> B.readFile ("/sys/devices/rbd" </> entry </> key)) ["pool", "pool_ns", "name", "current_snap"]
          pure (disk, values)
    _ -> fail "Not a whole disk of the kernel RBD client"
