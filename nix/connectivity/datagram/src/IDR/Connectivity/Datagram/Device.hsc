{-# LANGUAGE CApiFFI #-}

-- A TUN device without packet information or offloads: every read and write is
-- one whole IP packet with complete checksums.
module IDR.Connectivity.Datagram.Device (Device, withDevice, receive, transmit) where

#include <sys/ioctl.h>
#include <linux/if.h>
#include <linux/if_tun.h>

import Control.Concurrent (threadWaitRead)
import Control.Exception (bracket)
import Control.Monad (unless, when)
import Data.Bits ((.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word8)
import Foreign.C.Error (Errno, eAGAIN, eINTR, eIO, eNOBUFS, eNOMEM, getErrno, throwErrno, throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CShort, CSize (..), CULong (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Marshal.Utils (copyBytes, fillBytes)
import Foreign.Ptr (Ptr, castPtr, nullPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import System.Posix.IO (OpenFileFlags (cloexec, nonBlock), OpenMode (ReadWrite), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (CSsize (..), Fd (..))

foreign import capi unsafe "sys/ioctl.h ioctl" control :: CInt -> CULong -> Ptr () -> IO CInt

foreign import ccall unsafe "read" readFd :: CInt -> Ptr Word8 -> CSize -> IO CSsize

foreign import ccall unsafe "write" writeFd :: CInt -> Ptr Word8 -> CSize -> IO CSsize

newtype Device = Device Fd

-- The device belongs to the network namespace of the calling thread.
withDevice :: String -> (Device -> IO a) -> IO a
withDevice name use = bracket open closeFd $ \fd@(Fd raw) -> do
  unless (BS.length label > 0 && BS.length label < #{const IFNAMSIZ}) $
    fail ("Invalid TUN device name " ++ show name)
  allocaBytes #{size struct ifreq} $ \request -> do
    fillBytes request 0 #{size struct ifreq}
    BS.useAsCStringLen label $ \(bytes, size) -> copyBytes (castPtr request) bytes size
    #{poke struct ifreq, ifr_flags} request (#{const IFF_TUN} .|. #{const IFF_NO_PI} :: CShort)
    throwErrnoIfMinus1_ ("TUNSETIFF " ++ name) (control raw #{const TUNSETIFF} request)
    -- The kernel creates a device that is missing. Closing it removes it again.
    throwErrnoIfMinus1_ ("TUNGETIFF " ++ name) (control raw #{const TUNGETIFF} request)
    flags <- #{peek struct ifreq, ifr_flags} request :: IO CShort
    when (flags .&. #{const IFF_PERSIST} == 0) $ fail ("There is no persistent TUN device " ++ name)
  -- A persistent device keeps the offloads of its previous user.
  throwErrnoIfMinus1_ ("TUNSETOFFLOAD " ++ name) (control raw #{const TUNSETOFFLOAD} nullPtr)
  use (Device fd)
  where
    label = B.pack name
    open = openFd "/dev/net/tun" ReadWrite defaultFileFlags {nonBlock = True, cloexec = True}

-- Waits for a packet.
receive :: Device -> Ptr Word8 -> Int -> IO Int
receive device@(Device fd@(Fd raw)) buffer size = do
  n <- readFd raw buffer (fromIntegral size)
  if n >= 0
    then pure (fromIntegral n)
    else do
      errno <- getErrno
      if errno == eAGAIN
        then threadWaitRead fd >> receive device buffer size
        else if errno == eINTR then receive device buffer size else throwErrno "Read from TUN device"

-- False when the kernel did not take the packet, as while the link is down.
transmit :: Device -> ByteString -> IO Bool
transmit (Device (Fd raw)) packet = unsafeUseAsCStringLen packet $ \(bytes, size) ->
  let go = do
        n <- writeFd raw (castPtr bytes) (fromIntegral size)
        if n >= 0
          then pure True
          else do
            errno <- getErrno
            if errno == eINTR
              then go
              else if errno `elem` lost then pure False else throwErrno "Write to TUN device"
   in go
  where
    lost = [eIO, eAGAIN, eNOBUFS, eNOMEM] :: [Errno]
