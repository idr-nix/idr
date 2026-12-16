{-# LANGUAGE CApiFFI #-}

module Kernel
  ( Identity,
    identity,
    Kind (..),
    isNamespace,
    owner,
    parent,
    cookie,
    peerUserNamespace,
    withPin,
    send,
    receive,
  )
where

import Control.Concurrent (threadWaitRead, threadWaitWrite)
import Control.Exception (bracket_)
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BSI
import Data.ByteString.Unsafe qualified as BSU
import Data.Word (Word64, Word8)
import Foreign.C.Error (throwErrnoIfMinus1, throwErrnoIfMinus1RetryMayBlock, throwErrnoIfMinus1_)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import IDR.Common.File (touch)
import Network.Socket (Socket, withFdSocket)
import System.Directory (createDirectoryIfMissing, removeDirectoryRecursive)
import System.FilePath (takeDirectory)
import System.Posix.Files (deviceID, fileID, getFdStatus)
import System.Posix.Types (CSsize (..), DeviceID, Fd (..), FileID)

foreign import ccall unsafe "idr_send" c_send :: CInt -> CString -> CSize -> CInt -> IO CSsize

foreign import ccall unsafe "idr_receive" c_receive :: CInt -> Ptr Word8 -> CSize -> Ptr CInt -> IO CSsize

foreign import ccall unsafe "idr_peer_user_namespace" c_peer :: CInt -> IO CInt

foreign import ccall unsafe "idr_namespace_type" c_type :: Fd -> IO CInt

foreign import ccall unsafe "idr_namespace_owner" c_owner :: Fd -> IO CInt

foreign import ccall unsafe "idr_namespace_parent" c_parent :: Fd -> IO CInt

-- An unsafe call keeps its thread, which changes namespace and returns.
foreign import ccall unsafe "idr_network_cookie" c_cookie :: Fd -> Ptr Word64 -> IO CInt

foreign import ccall unsafe "idr_pin" c_pin :: Fd -> CString -> IO CInt

foreign import ccall unsafe "idr_unpin" c_unpin :: CString -> IO CInt

foreign import capi "sched.h value CLONE_NEWNET" cloneNewNet :: CInt

foreign import capi "sched.h value CLONE_NEWUSER" cloneNewUser :: CInt

-- Identifies a namespace for as long as someone holds a descriptor of it.
type Identity = (DeviceID, FileID)

identity :: Fd -> IO Identity
identity fd = (\s -> (deviceID s, fileID s)) <$> getFdStatus fd

data Kind = Network | User

isNamespace :: Kind -> Fd -> IO Bool
isNamespace kind fd = (== expected) <$> c_type fd
  where
    expected = case kind of
      Network -> cloneNewNet
      User -> cloneNewUser

-- The user namespace that owns a namespace.
owner :: Fd -> IO Fd
owner fd = Fd <$> throwErrnoIfMinus1 "Owner of a namespace" (c_owner fd)

-- The parent of a user namespace. The host's has none.
parent :: Fd -> IO Fd
parent fd = Fd <$> throwErrnoIfMinus1 "Parent of a user namespace" (c_parent fd)

cookie :: Fd -> IO Word64
cookie fd = alloca $ \out -> throwErrnoIfMinus1_ "Network namespace cookie" (c_cookie fd out) >> peek out

peerUserNamespace :: Socket -> IO Fd
peerUserNamespace sock = withFdSocket sock $ fmap Fd . throwErrnoIfMinus1 "User namespace of the caller" . c_peer

-- Makes a namespace available at a path for the duration of an action.
withPin :: FilePath -> Fd -> IO a -> IO a
withPin path fd = bracket_ pin unpin
  where
    pin = do
      createDirectoryIfMissing True (takeDirectory path)
      touch path
      withCString path $ throwErrnoIfMinus1_ ("Pin " ++ path) . c_pin fd
    unpin = do
      withCString path $ throwErrnoIfMinus1_ ("Unpin " ++ path) . c_unpin
      removeDirectoryRecursive (takeDirectory path)

send :: Socket -> ByteString -> Maybe Fd -> IO ()
send sock message fd = withFdSocket sock $ \raw -> BSU.unsafeUseAsCStringLen message $ \(bytes, size) -> do
  let descriptor = maybe (-1) (\(Fd n) -> n) fd
  _ <- throwErrnoIfMinus1RetryMayBlock "Send" (c_send raw bytes (fromIntegral size) descriptor) (threadWaitWrite (Fd raw))
  pure ()

-- One packet, empty once the peer has closed the connection. The caller owns
-- the descriptor, which an empty packet can carry too.
receive :: Socket -> IO (ByteString, Maybe Fd)
receive sock = withFdSocket sock $ \raw -> alloca $ \out -> do
  message <- BSI.createAndTrim limit $ \buffer ->
    fromIntegral
      <$> throwErrnoIfMinus1RetryMayBlock
        "Receive"
        (c_receive raw (castPtr buffer) (fromIntegral limit) out)
        (threadWaitRead (Fd raw))
  fd <- peek out
  pure (message, if fd < 0 then Nothing else Just (Fd fd))
  where
    limit = 65536
