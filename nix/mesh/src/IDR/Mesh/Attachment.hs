{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- A caller owns a network namespace and its lifetime. The mesh owns just
-- its pinned reference, its firewall and its WireGuard interface there.
module IDR.Mesh.Attachment
  ( Key,
    parseKey,
    keyText,
    Template,
    parseTemplate,
    templateName,
    parseLabel,
    Entry (..),
    Phase (..),
    workload,
    instanceWorkload,
    slot,
    profile,
    listing,
    readEntry,
    current,
    store,
    reserve,
    erase,
    root,
    viewFile,
    trustFile,
    namespaceInode,
    pin,
    unpin,
    pinned,
    announce,
    report,
    Changes,
    newChanges,
    changed,
    follow,
  )
where

import Control.Concurrent.STM (STM, TVar, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import Control.Monad (guard, unless, when)
import Data.Aeson hiding (Key)
import Data.Char (isAlphaNum, isAscii)
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Error (throwErrnoIfMinus1_)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CULong (..))
import Foreign.Ptr (Ptr, nullPtr)
import GHC.Generics (Generic)
import IDR.Common.State (Held (..), readHeld)
import IDR.Mesh.Common
import IDR.Mesh.Identity
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.PublicKey (PublicKey)
import IDR.Mesh.Readiness qualified as R
import System.Directory (createDirectoryIfMissing, removeDirectory)
import System.FilePath (dropExtension, takeDirectory, takeExtension, (<.>), (</>))
import System.Posix.Files (createSymbolicLink, deviceID, fileID, getFdStatus, getFileStatus, readSymbolicLink, setFileMode)
import System.Posix.Types (Fd (..))

newtype Key = Key {keyText :: Text}
  deriving stock (Eq, Ord)
  deriving newtype (ToJSON)

newtype Template = Template {templateName :: String}
  deriving stock (Eq, Ord)
  deriving newtype (ToJSON)

parseKey :: String -> Either String Key
parseKey name
  | lowerHex 64 (T.pack name) = Right (Key (T.pack name))
  | otherwise = Left "An attachment key needs 64 lowercase hexadecimal digits"

parseTemplate :: String -> Either String Template
parseTemplate name
  | c0 : _ <- name,
    length name <= 96
      && isAlphaNum c0
      && all (\c -> isAscii c && (isAlphaNum c || c `elem` ("_.-" :: String))) name =
      Right (Template name)
  | otherwise = Left "Invalid attachment template"

parseLabel :: String -> Either String InstanceName
parseLabel name = case fromJSON (String (T.pack name)) of
  Error err -> Left err
  Success valid -> Right valid

instance FromJSON Key where parseJSON = withText "attachment key" (either fail pure . parseKey . T.unpack)

instance FromJSON Template where parseJSON = withText "attachment template" (either fail pure . parseTemplate . T.unpack)

data Phase = Checking | Connecting | Attached | Fencing | Fenced deriving (Eq, Generic)

instance FromJSON Phase

instance ToJSON Phase

data Entry = Entry
  { key :: Key,
    template :: Template,
    mesh :: MeshPrefix,
    service :: ServiceId,
    label :: Maybe InstanceName,
    inode :: Integer,
    ownerAlias :: String,
    phase :: Phase,
    health :: R.Readiness
  }
  deriving (Eq, Generic)

instance FromJSON Entry

instance ToJSON Entry

prefix :: String
prefix = "idr-attached-"

workload :: Entry -> NS.Workload
workload e = instanceWorkload (key e) (template e)

instanceWorkload :: Key -> Template -> NS.Workload
instanceWorkload k t = either error id $ NS.parseService (prefix ++ T.unpack (keyText k) ++ "-" ++ templateName t)

slot :: String -> Maybe (Key, Template)
slot name = do
  raw <- stripPrefix prefix name
  let (token, rest) = splitAt 64 raw
  label' <- stripPrefix "-" rest
  k <- either (const Nothing) Just (parseKey token)
  t <- either (const Nothing) Just (parseTemplate label')
  pure (k, t)

-- Runtime instances reference their template's current generation in /etc.
profile :: String -> String
profile name = maybe name (("idr-template-" ++) . templateName . snd) (slot name)

root :: FilePath
root = "/run/idr-mesh-attachments"

recordFile, viewFile, trustFile :: Key -> FilePath
recordFile k = root </> T.unpack (keyText k) <.> "json"
viewFile k = root </> "views" </> T.unpack (keyText k) <.> "json"
trustFile k = root </> "trust" </> T.unpack (keyText k) <.> "json"

listing :: IO [Key]
listing = do
  entries <- listIfPresent root
  traverse (either fail pure . parseKey . dropExtension) (filter ((== ".json") . takeExtension) entries)

readEntry :: Key -> IO (Maybe Entry)
readEntry k =
  readHeld 1 parseJSON (recordFile k) >>= \case
    Absent -> pure Nothing
    Held e | key e == k -> pure (Just e)
    Held _ -> fail "Attachment record has the wrong key"
    -- A tunnel can still be up behind it.
    Unusable reason -> fail ("Unreadable attachment record: " ++ reason)

current :: String -> IO (Maybe Entry)
current name = case slot name of
  Nothing -> pure Nothing
  Just (k, t) -> do
    value <- readEntry k
    pure $ do
      e <- value
      guard (template e == t && phase e == Attached)
      pure e

store :: Entry -> IO ()
store e = atomicWriteWithMode 0o644 (recordFile (key e)) (encodeState 1 e)

ownerPath :: Entry -> FilePath
ownerPath e = root </> "net-" ++ show (inode e)

-- Keep the claim while the interface is missing. Otherwise a second
-- identity could attach during repair and the first DEL would remove it.
reserve :: Entry -> IO ()
reserve e = do
  prior <- optionalFile (readSymbolicLink (ownerPath e))
  let target = recordFile (key e)
  case prior of
    Nothing -> createSymbolicLink target (ownerPath e)
    Just currentOwner -> unless (currentOwner == target) (fail "Network namespace already attached")

erase :: Entry -> IO ()
erase e = do
  prior <- optionalFile (readSymbolicLink (ownerPath e))
  when (prior == Just (recordFile (key e))) (removeIfExists (ownerPath e))
  mapM_ removeIfExists [announcement (workload e), viewFile (key e), trustFile (key e), recordFile (key e)]

-- idr-networkd moves the peers of an announced interface to the path that
-- idr-connectivity selects, and makes room for the path's own headers. It has
-- no notification of a new peer, so replacing the file makes it look again.
announce :: NS.Workload -> IO ()
announce ns = do
  createDirectoryIfMissing False (takeDirectory (announcement ns))
  atomicWriteWithMode 0o644 (announcement ns) $
    encodeState 1 (object ["namespace" .= NS.path (NS.Pinned ns), "interface" .= ("idr-mesh" :: Text)])

announcement :: NS.Workload -> FilePath
announcement ns = "/run/idr-network/wireguard" </> NS.serviceName ns <.> "json"

report :: String -> PublicKey -> IO R.Report
report name owner = do
  e <- current name >>= maybe (fail "Attachment is not active") pure
  pure (R.Report owner (Just (T.take 32 (keyText (key e)))) (health e))

-- The agent's notifications of changed records, numbered as they arrive.
-- Records that have none since `missed` count as changed by it.
data Notices = Notices {latest, missed :: Int, records :: Map Key Int}

newtype Changes = Changes (TVar Notices)

newChanges :: IO Changes
newChanges = Changes <$> newTVarIO (Notices 0 0 Map.empty)

-- Nothing stands for every record, as after a lost notification.
changed :: Changes -> Maybe Key -> STM ()
changed (Changes notices) which = modifyTVar' notices $ \n ->
  let now = latest n + 1
   in maybe (Notices now now Map.empty) (\k -> n {latest = now, records = Map.insert k now (records n)}) which

-- Call it before reading the record. The action then waits for the next
-- notification, also one that arrived while reading.
follow :: Changes -> Key -> IO (STM ())
follow (Changes notices) k = do
  seen <- stamp <$> readTVarIO notices
  pure (readTVar notices >>= check . (/= seen) . stamp)
  where
    stamp n = Map.findWithDefault (missed n) k (records n)

descriptor :: Fd -> FilePath
descriptor (Fd n) = "/proc/self/fd" </> show n

foreign import capi "linux/nsfs.h value NS_GET_NSTYPE" namespaceType :: CULong

foreign import capi "linux/sched.h value CLONE_NEWNET" network :: CInt

foreign import capi unsafe "sys/ioctl.h ioctl" ioctl :: CInt -> CULong -> IO CInt

namespaceInode :: Fd -> IO Integer
namespaceInode fd@(Fd raw) = do
  actual <- getFdStatus fd
  kind <- ioctl raw namespaceType
  self <- getFileStatus "/proc/self/ns/net"
  host <- getFileStatus "/run/idr-network/root"
  unless (kind == network && deviceID actual == deviceID self && deviceID host == deviceID self && fileID actual `notElem` [fileID self, fileID host]) $
    fail "Expected a separate network namespace"
  pure (toInteger (fileID actual))

foreign import capi "sys/mount.h value MS_BIND" bindFlag :: CULong

foreign import ccall unsafe "mount" mount :: CString -> CString -> CString -> CULong -> Ptr () -> IO CInt

-- Use the received descriptor directly. A caller may run in a different
-- mount namespace and its original pathname may already have disappeared.
pin :: Entry -> Fd -> IO ()
pin e fd = do
  let handle = NS.Pinned (workload e)
      path = NS.path handle
      directory = takeDirectory path
  exists <- pinned e
  unless exists $ do
    createDirectoryIfMissing True directory
    setFileMode directory 0o700
    touch path
    withCString (descriptor fd) $ \source -> withCString path $ \target ->
      throwErrnoIfMinus1_ "Pin mesh network namespace" (mount source target nullPtr bindFlag nullPtr)
    pinned e >>= flip unless (fail "Could not pin the network namespace")

pinned :: Entry -> IO Bool
pinned e = do
  let handle = NS.Pinned (workload e)
  exists <- NS.available handle
  when exists $ do
    actual <- fileID <$> getFileStatus (NS.path handle)
    unless (toInteger actual == inode e) (fail "Attachment namespace identity changed")
  pure exists

unpin :: Entry -> IO ()
unpin e = do
  let path = NS.path (NS.Pinned (workload e))
  present <- pinned e
  when present (NS.runHere ["umount", "--lazy", path])
  removeIfExists path
  _ <- optionalFile (removeDirectory (takeDirectory path))
  pure ()
