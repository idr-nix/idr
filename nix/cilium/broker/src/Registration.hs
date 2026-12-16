-- The worker whose requests the broker serves, as the host describes it, and
-- the proof that a caller and a namespace belong to it.
module Registration (Worker (..), Unavailable (..), withWorker, authorize, owns) where

import Control.Exception (Exception (displayException), bracket, throwIO)
import Control.Monad (unless, when)
import Data.Aeson (FromJSON (parseJSON), eitherDecodeStrict', withObject, (.:))
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Word (Word32)
import IDR.Common.File (optionalFile)
import Kernel
import Network.Socket (Socket, getPeerCredential)
import System.IO (hClose)
import System.Posix.Files (deviceID, fileID, fileMode, fileOwner, getFdStatus, getFileStatus, isRegularFile)
import System.Posix.IO (OpenFileFlags (cloexec, nofollow, nonBlock), OpenMode (ReadOnly), closeFd, defaultFileFlags, fdToHandle, openFd)
import System.Posix.Types (Fd)
import Wire (Refusal (..))

data Description = Description
  { generation :: Text,
    userPath, netPath :: FilePath,
    rootUid :: Word32
  }

-- Other fields of the description are for other programs.
instance FromJSON Description where
  parseJSON = withObject "worker" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "unsupported version"
    isolation <- o .: "isolation"
    unless (isolation == ("userNamespace" :: Text)) $ fail "not an isolated worker"
    namespaces <- o .: "namespaces"
    root <- o .: "ids" >>= (.: "root")
    Description <$> o .: "generation" <*> namespaces .: "user" <*> namespaces .: "net" <*> root .: "uid"

data Worker = Worker {generation :: Text, user :: Identity, uid :: Word32}

-- There is no worker to serve now. It may start later.
newtype Unavailable = Unavailable String deriving (Show)

instance Exception Unavailable where displayException (Unavailable reason) = reason

open :: FilePath -> IO Fd
open path = openFd path ReadOnly defaultFileFlags {cloexec = True, nofollow = True, nonBlock = True}

-- The pinned user namespace stays open during the action, so that its inode
-- number names no other.
withWorker :: FilePath -> (Worker -> IO a) -> IO a
withWorker path action = do
  d :: Description <- optionalFile (open path) >>= maybe (throwIO (Unavailable "the worker is not registered")) describe
  bracket (openPin d.userPath) closeFd $ \fd -> do
    isUser <- isNamespace User fd
    user <- identity fd
    host <- current "user"
    unless (isUser && user /= host) $ throwIO (Refusal "the registered user namespace is not a worker's")
    net <- status d.netPath
    own <- current "net"
    unless (net == own) $ throwIO (Refusal "the registered worker has another network namespace")
    when (d.rootUid == 0) $ throwIO (Refusal "the registered worker runs as root of the host")
    action (Worker d.generation user d.rootUid)
  where
    openPin pin = optionalFile (open pin) >>= maybe (throwIO (Unavailable "the worker's namespaces are gone")) pure
    current kind = status ("/proc/self/ns/" ++ kind)
    status file = (\s -> (deviceID s, fileID s)) <$> getFileStatus file
    describe fd = bracket (fdToHandle fd) hClose $ \handle -> do
      file <- getFdStatus fd
      unless (isRegularFile file && fileOwner file == 0 && fileMode file .&. 0o022 == 0) $
        throwIO (Refusal ("others can change " ++ path))
      BS.hGetContents handle >>= either (\e -> throwIO (Refusal (path ++ ": " ++ e))) pure . eitherDecodeStrict'

authorize :: Worker -> Socket -> IO ()
authorize worker conn = do
  (_, uid, _) <- getPeerCredential conn
  caller <- bracket (peerUserNamespace conn) closeFd identity
  unless (caller == worker.user && fmap fromIntegral uid == Just worker.uid) $
    throwIO (Refusal "the caller is not the worker's root")

-- Whether the worker's user namespace, or one below it, owns the network
-- namespace. Linux nests user namespaces at most 32 deep.
owns :: Worker -> Fd -> IO Bool
owns worker fd = do
  network <- isNamespace Network fd
  if network then bracket (owner fd) closeFd (ascend (33 :: Int)) else pure False
  where
    ascend depth user = do
      here <- identity user
      host <- (\s -> (deviceID s, fileID s)) <$> getFileStatus "/proc/self/ns/user"
      if
        | here == worker.user -> pure True
        | here == host || depth == 0 -> pure False
        | otherwise -> bracket (parent user) closeFd (ascend (depth - 1))
