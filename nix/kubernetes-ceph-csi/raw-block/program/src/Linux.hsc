{-# LANGUAGE CApiFFI #-}

-- Loop devices, block device generations and socket peers.
module Linux
  ( Loop (..),
    Control,
    withControl,
    loops,
    attach,
    clear,
    diskSequence,
    Peer,
    withPeer,
    present,
    peerPath,
  )
where

#include <linux/fs.h>
#include <linux/loop.h>
#include <sys/file.h>
#include <sys/socket.h>

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, try)
import Control.Monad (void)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Char (isDigit)
import Data.List (stripPrefix)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Word (Word32, Word64)
import Foreign.C.Error (Errno (Errno), eBUSY, eNOENT, eNXIO, getErrno, throwErrno, throwErrnoIfMinus1, throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CULong (..))
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Utils (copyBytes, fillBytes)
import Foreign.Ptr (Ptr, nullPtr, plusPtr)
import Foreign.Storable (peek, peekByteOff, pokeByteOff)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.File (optionalFile)
import Network.Socket (Socket, SocketOption (SockOpt), getSocketOption)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.Posix.IO (OpenFileFlags (cloexec, nonBlock), OpenMode (ReadOnly, ReadWrite), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd (..))

foreign import capi safe "sys/ioctl.h ioctl" ioctl :: CInt -> CULong -> Ptr a -> IO CInt

foreign import capi safe "sys/file.h flock" flock :: CInt -> CInt -> IO CInt

data Loop = Loop
  { number :: Int,
    -- What the creator wrote into lo_file_name. Only host root can set it.
    tag :: B.ByteString,
    -- The device number of the block device behind it.
    holds :: Word64,
    -- As seen from this process. The path ends with the mount namespace
    -- that it was opened in, and then reads "/".
    backing :: FilePath
  }

newtype Control = Control Fd

opened :: FilePath -> OpenMode -> (Fd -> IO a) -> IO a
opened path mode = bracket (openFd path mode defaultFileFlags {cloexec = True, nonBlock = True}) closeFd

-- systemd takes the same lock around its own changes of loop devices.
withControl :: (Control -> IO a) -> IO a
withControl action = opened "/dev/loop-control" ReadWrite $ \fd@(Fd raw) -> do
  throwErrnoIfMinus1_ "lock /dev/loop-control" (flock raw #{const LOCK_EX})
  action (Control fd)

node :: Int -> FilePath
node n = "/dev/loop" ++ show n

-- Nothing for a device that is unbound, being detached or removed.
whileOpen :: Int -> (Fd -> IO (Maybe a)) -> IO (Maybe a)
whileOpen n action =
  try (opened (node n) ReadOnly action) >>= \case
    Right result -> pure result
    Left e
      | Just code <- ioe_errno e, Errno code `elem` [eNXIO, eNOENT] -> pure Nothing
      | otherwise -> ioError e

-- The kernel neither detaches nor reuses a bound device that is open.
inspect :: Int -> Fd -> IO (Maybe Loop)
inspect n (Fd fd) = allocaBytes #{size struct loop_info64} $ \info -> do
  throwErrnoIfMinus1_ ("inspect " ++ node n) (ioctl fd #{const LOOP_GET_STATUS64} info)
  label <- B.packCStringLen (info `plusPtr` #{offset struct loop_info64, lo_file_name}, #{const LO_NAME_SIZE})
  device <- #{peek struct loop_info64, lo_rdevice} info
  fmap (Loop n (B.takeWhile (/= '\0') label) device . B.unpack . B.dropWhileEnd (== '\n'))
    <$> optionalFile (B.readFile ("/sys/block/loop" ++ show n </> "loop/backing_file"))

loops :: Control -> IO [Loop]
loops _ = do
  names <- listDirectory "/sys/block"
  let numbers = [read digits | Just digits <- map (stripPrefix "loop") names, not (null digits), all isDigit digits]
  catMaybes <$> mapM (\n -> whileOpen n (inspect n)) numbers

-- The read-only loop device keeps the block device open, so that the
-- kernel cannot give its number to another image. Nothing reads through it.
attach :: Control -> B.ByteString -> Fd -> IO Loop
attach (Control (Fd ctl)) label (Fd device) = go (16 :: Int)
  where
    go 0 = fail "No free loop device"
    go attempts = do
      n <- fromIntegral <$> throwErrnoIfMinus1 "find a free loop device" (ioctl ctl #{const LOOP_CTL_GET_FREE} nullPtr)
      bound <- whileOpen n $ \fd@(Fd raw) -> allocaBytes #{size struct loop_config} $ \config -> do
        fillBytes config 0 #{size struct loop_config}
        #{poke struct loop_config, fd} config (fromIntegral device :: Word32)
        #{poke struct loop_config, info.lo_flags} config (#{const LO_FLAGS_READ_ONLY} :: Word32)
        unsafeUseAsCStringLen (B.take (#{const LO_NAME_SIZE} - 1) label) $ \(source, size) ->
          copyBytes (config `plusPtr` #{offset struct loop_config, info.lo_file_name}) source size
        result <- ioctl raw #{const LOOP_CONFIGURE} config
        errno <- getErrno
        if
          | result /= -1 -> inspect n fd
          -- Somebody who does not take the lock was faster.
          | errno == eBUSY -> pure Nothing
          | otherwise -> throwErrno ("attach " ++ node n)
      maybe (go (attempts - 1)) pure bound

-- The kernel detaches a loop device at its last close, which another
-- opener such as udev can delay. Report whether it is gone.
clear :: Control -> Loop -> IO Bool
clear _ loop = do
  _ <- whileOpen loop.number $ \fd@(Fd raw) ->
    inspect loop.number fd >>= \case
      Just now | same now -> Just <$> throwErrnoIfMinus1_ ("clear " ++ node loop.number) (ioctl raw #{const LOOP_CLR_FD} nullPtr)
      _ -> pure Nothing
  gone (100 :: Int)
  where
    same now = now.tag == loop.tag && now.holds == loop.holds
    gone attempts =
      whileOpen loop.number (inspect loop.number) >>= \case
        Just now
          | same now -> if attempts == 0 then pure False else threadDelay 50000 >> gone (attempts - 1)
        _ -> pure True

-- Unique for every disk since boot, unlike its device number.
diskSequence :: Fd -> IO Word64
diskSequence (Fd fd) = alloca $ \value -> do
  throwErrnoIfMinus1_ "read the disk sequence" (ioctl fd #{const BLKGETDISKSEQ} value)
  peek value

data Peer = Peer Fd String

-- The process that connected.
withPeer :: Socket -> (Peer -> IO a) -> IO a
withPeer sock action = bracket (Fd . fromIntegral <$> getSocketOption sock (SockOpt #{const SOL_SOCKET} #{const SO_PEERPIDFD})) closeFd $ \pidfd -> do
  pid <- running pidfd
  action (Peer pidfd pid)

running :: Fd -> IO String
running pidfd = do
  info <- B.lines <$> B.readFile ("/proc/self/fdinfo" </> show pidfd)
  case mapMaybe (B.stripPrefix (B.pack "Pid:")) info of
    [value] | pid <- B.unpack (B.strip value), all isDigit pid, pid /= "0" -> pure pid
    _ -> fail "The caller is gone"

-- While this succeeds, earlier reads below peerPath cannot have met another
-- process with the same number.
present :: Peer -> IO ()
present (Peer pidfd _) = void (running pidfd)

peerPath :: Peer -> FilePath -> FilePath
peerPath (Peer _ pid) path = "/proc" </> pid </> path
