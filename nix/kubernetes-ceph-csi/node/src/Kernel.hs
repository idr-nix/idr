module Kernel
  ( Path (..),
    below,
    readWorkerFile,
    withWorkerDirectory,
    fdPath,
    ensureDirectory,
    listenIn,
    MountId (..),
    Content (..),
    attach,
    replace,
    topMount,
    detach,
    withIdMap,
    applyGroup,
  )
where

import Control.Exception (bracket, onException)
import Control.Monad (when)
import Data.Aeson (FromJSON, ToJSON)
import Data.ByteString qualified as B
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Foreign.C.Error (throwErrnoIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CLong (..), CUInt (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import System.IO (hClose)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.IO (closeFd, fdToHandle)
import System.Posix.Types (Fd (..))

foreign import ccall safe "idr_open" cOpen :: Fd -> CString -> CLong -> CInt -> IO CInt

foreign import ccall safe "idr_directory" cDirectory :: Fd -> CString -> CUInt -> IO CInt

foreign import ccall safe "idr_listen" cListen :: Fd -> CString -> CUInt -> IO CInt

foreign import ccall safe "idr_mount_id" cMountId :: Fd -> Ptr Word64 -> IO CInt

foreign import ccall safe "idr_map" cMap :: CString -> Fd -> CInt -> IO CInt

foreign import ccall safe "idr_placeholder" cPlaceholder :: IO CInt

foreign import ccall safe "idr_attach" cAttach :: Fd -> Fd -> Fd -> CInt -> CInt -> IO CInt

foreign import ccall safe "idr_detach" cDetach :: Fd -> CString -> CString -> Word64 -> IO CInt

foreign import ccall safe "idr_user_namespace" cUserNamespace :: CString -> CString -> IO CInt

foreign import ccall safe "idr_group" cGroup :: CString -> CUInt -> CInt -> IO CInt

-- A directory in the worker's mount view and an entry in it.
data Path = Path {directory :: Text, entry :: Text} deriving (Eq, Ord, Show)

below :: Path -> FilePath
below path = T.unpack (path.directory <> "/" <> path.entry)

newtype MountId = MountId Word64 deriving newtype (Eq, Show, FromJSON, ToJSON)

flag :: Bool -> CInt
flag = fromIntegral . fromEnum

descriptor :: String -> IO CInt -> (Fd -> IO a) -> IO a
descriptor what open = bracket (Fd <$> throwErrnoIfMinus1 what open) closeFd

-- The worker owns these files, so a reader bounds what it takes. Links
-- stay within the worker's view.
readWorkerFile :: Fd -> Word -> FilePath -> IO B.ByteString
readWorkerFile namespace owner path = do
  fd <- withCString path $ \p -> Fd <$> throwErrnoIfMinus1 path (cOpen namespace p (fromIntegral owner) 1)
  bracket (fdToHandle fd `onException` closeFd fd) hClose $ \handle -> do
    content <- B.hGet handle 1048577
    when (B.length content > 1048576) $ fail (path ++ " is too large")
    pure content

withWorkerDirectory :: Fd -> FilePath -> (Fd -> IO a) -> IO a
withWorkerDirectory namespace path =
  descriptor path (withCString path $ \p -> cOpen namespace p (-1) 0)

-- Opens the same file in every mount namespace.
fdPath :: Fd -> FilePath
fdPath fd = "/proc/self/fd/" ++ show fd

ensureDirectory :: Fd -> Text -> Word -> (Fd -> IO a) -> IO a
ensureDirectory parent name owner =
  descriptor (T.unpack name) (withCString (T.unpack name) $ \n -> cDirectory parent n (fromIntegral owner))

-- A socket in the directory for the worker's given user.
listenIn :: Fd -> Text -> Word -> IO CInt
listenIn parent name owner =
  withCString (T.unpack name) $ \n -> throwErrnoIfMinus1 ("socket " ++ T.unpack name) (cListen parent n (fromIntegral owner))

identify :: Fd -> IO MountId
identify fd = alloca $ \p -> do
  _ <- throwErrnoIfMinus1 "mount ID" (cMountId fd p)
  MountId <$> peek p

-- Disk IDs from 0 appear as the host's IDs from the given ones.
withIdMap :: Integer -> Integer -> (Fd -> IO a) -> IO a
withIdMap first count =
  descriptor "ID map" (withCString (unwords ["0", show first, show count]) $ \line -> cUserNamespace line line)

applyGroup :: FilePath -> Word -> Bool -> IO ()
applyGroup path group mismatch = do
  _ <- withCString path $ \p -> throwErrnoIfMinus1 ("fsGroup of " ++ path) (cGroup p (fromIntegral group) (flag mismatch))
  pure ()

-- What to show at a target: a host directory through an ID map, or the
-- placeholder that no container can use.
data Content = Volume FilePath Fd Bool | Placeholder

-- The mount's ID is recorded before the mount is attached, so that an
-- interrupted call leaves nothing unknown behind.
attach :: Fd -> Path -> Word -> Content -> (MountId -> IO ()) -> IO ()
attach namespace path owner content record =
  mounted content $ \tree ->
    withWorkerDirectory namespace (T.unpack path.directory) $ \parent ->
      ensureDirectory parent path.entry owner $ \target -> put namespace path tree target content False record

-- Puts a volume beneath the placeholder, which the caller then detaches.
replace :: Fd -> Path -> Content -> (MountId -> IO ()) -> IO ()
replace namespace path content record =
  mounted content $ \tree ->
    withWorkerDirectory namespace (below path) $ \target -> put namespace path tree target content True record

mounted :: Content -> (Fd -> IO a) -> IO a
mounted Placeholder = descriptor "placeholder" cPlaceholder
mounted (Volume source users readonly) =
  descriptor ("ID-mapped mount of " ++ source) (withCString source $ \s -> cMap s users (flag readonly))

put :: Fd -> Path -> Fd -> Fd -> Content -> Bool -> (MountId -> IO ()) -> IO ()
put namespace path tree target content beneath record = do
  identify tree >>= record
  let unbindable = case content of Placeholder -> True; Volume {} -> False
  _ <- throwErrnoIfMinus1 ("mount " ++ below path) (cAttach namespace tree target (flag unbindable) (flag beneath))
  pure ()

-- The topmost mount at a path, unless the path is a plain directory or gone.
topMount :: Fd -> Path -> IO (Maybe MountId)
topMount namespace path = do
  found <- tryIOError (withWorkerDirectory namespace (below path) identify)
  case found of
    Left e | isDoesNotExistError e -> pure Nothing
    Left e -> ioError e
    Right top -> do
      around <- withWorkerDirectory namespace (T.unpack path.directory) identify
      pure (if top == around then Nothing else Just top)

-- Fails if another mount covers the path meanwhile.
detach :: Fd -> Path -> MountId -> IO ()
detach namespace path (MountId expected) = do
  _ <- withCString (below path) $ \p ->
    withCString (T.unpack path.directory) $ \d ->
      throwErrnoIfMinus1 ("unmount " ++ below path) (cDetach namespace p d expected)
  pure ()
