{-# LANGUAGE CApiFFI #-}

-- System calls that the Haskell libraries do not cover.
module Linux
  ( openBeneath,
    locateFile,
    handlePath,
    changeOwner,
    syncHandle,
    newWatch,
    addWatch,
    watchEvents,
    allowAnyAddress,
    memoryFile,
  )
where

import Control.Concurrent (threadWaitRead)
import Control.Exception (bracketOnError)
import Data.Bits ((.|.))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as BC
import Data.Word (Word32, Word64)
import Foreign.C.Error (eAGAIN, eINTR, getErrno, throwErrno, throwErrnoIfMinus1, throwErrnoIfMinus1_, throwErrnoPathIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CLong (..), CSize (..), CUInt (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Marshal.Utils (with)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Network.Socket (Socket, withFdSocket)
import System.FilePath ((</>))
import System.Posix.IO (closeFd)
import System.Posix.Types (CSsize (..), Fd (..))

foreign import capi "sys/syscall.h value SYS_openat2" sysOpenat2 :: CLong

foreign import capi "fcntl.h value O_DIRECTORY" oDirectory :: CInt

foreign import capi "fcntl.h value O_CLOEXEC" oCloexec :: CInt

foreign import capi "fcntl.h value O_NONBLOCK" oNonblock :: CInt

foreign import capi "linux/openat2.h value RESOLVE_BENEATH" resolveBeneath :: CInt

foreign import capi "linux/openat2.h value RESOLVE_NO_SYMLINKS" resolveNoSymlinks :: CInt

foreign import capi "linux/openat2.h value RESOLVE_NO_MAGICLINKS" resolveNoMagic :: CInt

foreign import ccall safe "syscall" openat2 :: CLong -> CInt -> CString -> Ptr () -> CSize -> IO CLong

-- Opens a path below a directory whose content another, less trusted user
-- controls. With `follow`, symlinks resolve as long as they stay beneath. A
-- pipe there does not block.
openBeneath :: Bool -> Bool -> Fd -> FilePath -> IO Fd
openBeneath follow directory =
  resolving (oCloexec .|. oNonblock .|. (if directory then oDirectory else 0)) (resolveBeneath .|. resolveNoMagic .|. (if follow then 0 else resolveNoSymlinks))

resolving :: CInt -> CInt -> Fd -> FilePath -> IO Fd
resolving flags resolve (Fd base) path =
  withCString path $ \name -> allocaBytes 24 $ \how -> do
    pokeByteOff how 0 (fromIntegral flags :: Word64)
    pokeByteOff how 8 (0 :: Word64)
    pokeByteOff how 16 (fromIntegral resolve :: Word64)
    Fd . fromIntegral <$> throwErrnoPathIfMinus1 "openat2" path (openat2 sysOpenat2 base name how 24)

foreign import capi "fcntl.h value O_PATH" oPath :: CInt

-- The file at an absolute path whose links a less trusted user controls. It
-- is not opened, so a device or pipe at the end of them has no effect.
locateFile :: FilePath -> IO Fd
locateFile path = resolving (oPath .|. oCloexec) resolveNoMagic (Fd (-1)) path

-- A name below an open directory, for calls that take a path.
handlePath :: Fd -> FilePath -> FilePath
handlePath (Fd n) name = "/proc/self/fd" </> show n </> name

foreign import ccall unsafe "fchown" fchown :: CInt -> CUInt -> CUInt -> IO CInt

changeOwner :: Fd -> Word32 -> Word32 -> IO ()
changeOwner (Fd fd) uid gid = throwErrnoIfMinus1_ "fchown" (fchown fd (CUInt uid) (CUInt gid))

foreign import ccall safe "fsync" fsync :: CInt -> IO CInt

syncHandle :: Fd -> IO ()
syncHandle (Fd fd) = throwErrnoIfMinus1_ "fsync" (fsync fd)

foreign import capi "sys/inotify.h value IN_CLOEXEC" inCloexec :: CInt

foreign import capi "sys/inotify.h value IN_NONBLOCK" inNonblock :: CInt

foreign import capi "sys/inotify.h value IN_MOVED_TO" inMovedTo :: Word32

foreign import capi "sys/inotify.h value IN_MOVED_FROM" inMovedFrom :: Word32

foreign import capi "sys/inotify.h value IN_CREATE" inCreate :: Word32

foreign import capi "sys/inotify.h value IN_DELETE" inDelete :: Word32

foreign import capi "sys/inotify.h value IN_CLOSE_WRITE" inCloseWrite :: Word32

foreign import capi "sys/inotify.h value IN_ONLYDIR" inOnlydir :: Word32

foreign import ccall unsafe "inotify_init1" inotifyInit :: CInt -> IO CInt

foreign import ccall unsafe "inotify_add_watch" inotifyAdd :: CInt -> CString -> Word32 -> IO CInt

-- The watch lives as long as any copy of the descriptor, also in a process
-- that could not open the directory itself.
newWatch :: [FilePath] -> IO Fd
newWatch paths = bracketOnError (Fd <$> throwErrnoIfMinus1 "inotify_init1" (inotifyInit (inCloexec .|. inNonblock))) closeFd $ \fd ->
  fd <$ mapM_ (addWatch fd) paths

addWatch :: Fd -> FilePath -> IO ()
addWatch (Fd fd) path = withCString path $ \name ->
  throwErrnoIfMinus1_ ("Watch " ++ path) (inotifyAdd fd name (inMovedTo .|. inMovedFrom .|. inCreate .|. inDelete .|. inCloseWrite .|. inOnlydir))

foreign import ccall unsafe "read" readRaw :: CInt -> Ptr () -> CSize -> IO CSsize

-- The names of the next batch of changes. Nothing when events were lost or
-- the directory went away, after which the caller reads everything again.
watchEvents :: Fd -> IO (Maybe [FilePath])
watchEvents fd@(Fd raw) = allocaBytes size $ \buffer -> go buffer
  where
    size = 65536
    go buffer = do
      n <- readRaw raw buffer (fromIntegral size)
      if n > 0
        then sequence <$> parse buffer 0 (fromIntegral n)
        else do
          err <- getErrno
          if err `elem` [eAGAIN, eINTR]
            then threadWaitRead fd >> go buffer
            else throwErrno "Read directory changes"
    parse :: Ptr () -> Int -> Int -> IO [Maybe FilePath]
    parse buffer offset end
      | offset >= end = pure []
      | otherwise = do
          mask <- peekByteOff buffer (offset + 4) :: IO Word32
          len <- peekByteOff buffer (offset + 12) :: IO Word32
          name <- B.packCStringLen (castPtr (buffer `plusPtr` (offset + 16)), fromIntegral len)
          -- IN_Q_OVERFLOW, IN_IGNORED, IN_UNMOUNT
          let lost = mask `elem` [0x4000, 0x8000, 0x2000]
          rest <- parse buffer (offset + 16 + fromIntegral len) end
          pure ((if lost then Nothing else Just (BC.unpack (BC.takeWhile (/= '\0') name))) : rest)

foreign import capi "netinet/in.h value IPPROTO_IP" ipprotoIP :: CInt

foreign import capi "netinet/in.h value IP_FREEBIND" ipFreebind :: CInt

foreign import ccall unsafe "setsockopt" setsockopt :: CInt -> CInt -> CInt -> Ptr CInt -> CUInt -> IO CInt

-- The runtime brings up the loopback interface concurrently with CNI.
allowAnyAddress :: Socket -> IO ()
allowAnyAddress sock = withFdSocket sock $ \fd -> with 1 $ \one ->
  throwErrnoIfMinus1_ "IP_FREEBIND" (setsockopt fd ipprotoIP ipFreebind one 4)

foreign import capi "sys/mman.h value MFD_CLOEXEC" memfdCloexec :: CUInt

foreign import capi unsafe "sys/mman.h memfd_create" memfdCreate :: CString -> CUInt -> IO CInt

memoryFile :: IO Fd
memoryFile = withCString "idr-pod-mesh" $ \name -> Fd <$> throwErrnoIfMinus1 "memfd_create" (memfdCreate name memfdCloexec)
