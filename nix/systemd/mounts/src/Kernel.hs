module Kernel
  ( Namespace,
    withNamespace,
    inNamespace,
    namespaceId,
    newNamespace,
    pin,
    bind,
    isolate,
    anchor,
    share,
    unmount,
    withDirectory,
    fdPath,
    clone,
    install,
    mountId,
    parentId,
    sharedParent,
    mounted,
    below,
    peerPidfd,
    processId,
  )
where

import Control.Exception (bracket, finally, onException)
import Control.Monad (when)
import Data.List (isPrefixOf)
import Foreign.C.Error (throwErrnoIfMinus1, throwErrnoIfMinus1_)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import System.IO (readFile')
import System.Posix.Files (fileID, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd (..))

foreign import ccall unsafe "peer_pidfd" peer :: CInt -> IO CInt

foreign import ccall unsafe "private_namespace" private :: IO CInt

foreign import ccall unsafe "enter_namespace" enter :: Fd -> IO CInt

foreign import ccall unsafe "bind_path" bindPath :: CString -> CString -> IO CInt

foreign import ccall unsafe "share_tree" shareTree :: CString -> CString -> IO CInt

foreign import ccall unsafe "isolate" isolatePath :: CString -> IO CInt

foreign import ccall unsafe "anchor" anchorPath :: CString -> CInt -> IO CInt

foreign import ccall unsafe "unmount_path" umount :: CString -> IO CInt

foreign import ccall unsafe "directory_fd" directory :: CString -> IO CInt

foreign import ccall unsafe "clone_tree" cloneTree :: Fd -> IO CInt

foreign import ccall unsafe "receive_only" slave :: Fd -> IO CInt

foreign import ccall unsafe "put_tree" putTree :: Fd -> Fd -> CInt -> IO CInt

newtype Namespace = Namespace Fd

withNamespace :: FilePath -> (Namespace -> IO a) -> IO a
withNamespace path action = bracket (openFd path ReadOnly defaultFileFlags) closeFd (action . Namespace)

namespaceId :: Namespace -> IO String
namespaceId (Namespace fd) = show . fileID <$> getFdStatus fd

-- The executable uses the single-threaded RTS. Return to the host
-- before opening state files or executing programs.
inNamespace :: Namespace -> IO a -> IO a
inNamespace (Namespace fd) action = returning $ do
  throwErrnoIfMinus1_ "setns" (enter fd)
  action

returning :: IO a -> IO a
returning action = withNamespace "/proc/self/ns/mnt" $ \(Namespace host) ->
  action `finally` throwErrnoIfMinus1_ "return to host" (enter host)

newNamespace :: IO ()
newNamespace = throwErrnoIfMinus1_ "unshare mount namespace" private

pin :: FilePath -> IO () -> IO ()
pin dest setup = withNamespace "/proc/self/ns/mnt" $ \(Namespace host) -> returning $ do
  newNamespace
  setup
  withNamespace "/proc/self/ns/mnt" $ \(Namespace ns) -> do
    throwErrnoIfMinus1_ "return to pin" (enter host)
    bind (fdPath ns) dest

bind, share :: FilePath -> FilePath -> IO ()
bind a b = withCString a $ \s -> withCString b $ \t -> throwErrnoIfMinus1_ ("bind " ++ b) (bindPath s t)
share a b = withCString a $ \s -> withCString b $ \t -> throwErrnoIfMinus1_ ("share " ++ a) (shareTree s t)

isolate, unmount :: FilePath -> IO ()
isolate path = withCString path $ \p -> throwErrnoIfMinus1_ ("make private " ++ path) (isolatePath p)
unmount path = withCString path $ \p -> throwErrnoIfMinus1_ ("unmount " ++ path) (umount p)

anchor :: FilePath -> Bool -> IO ()
anchor path receive = withCString path $ \p ->
  throwErrnoIfMinus1_ ("make mount anchor " ++ path) (anchorPath p (if receive then 1 else 0))

withDirectory :: FilePath -> (Fd -> IO a) -> IO a
withDirectory path = bracket (Fd <$> withCString path (throwErrnoIfMinus1 path . directory)) closeFd

fdPath :: Fd -> FilePath
fdPath fd = "/proc/self/fd/" ++ show fd

clone :: Fd -> Bool -> IO Fd
clone source receive = do
  fd <- Fd <$> throwErrnoIfMinus1 "open_tree" (cloneTree source)
  when receive (throwErrnoIfMinus1_ "receive-only tree" (slave fd)) `onException` closeFd fd
  pure fd

parentId :: String -> IO String
parentId identity = do
  entries <- lines <$> readFile' "/proc/self/mountinfo"
  case [parent | child : parent : _ <- map words entries, child == identity] of
    [parent] -> pure parent
    _ -> fail ("Missing mount " ++ identity)

sharedParent :: String -> IO Bool
sharedParent identity = do
  parent <- parentId identity
  entries <- lines <$> readFile' "/proc/self/mountinfo"
  pure (or [any ("shared:" `isPrefixOf`) fields | key : fields <- map words entries, key == parent])

install :: Fd -> FilePath -> Bool -> IO ()
install tree path beneath = withDirectory path $ \target ->
  throwErrnoIfMinus1_ ("move_mount " ++ path) (putTree tree target (if beneath then 1 else 0))

peerPidfd :: CInt -> IO Fd
peerPidfd socket = Fd <$> throwErrnoIfMinus1 "SO_PEERPIDFD" (peer socket)

field :: String -> Fd -> IO String
field name fd = do
  info <- readFile' ("/proc/self/fdinfo/" ++ show fd)
  case [v | [key, v] <- map words (lines info), key == name] of
    [v] -> pure v
    _ -> fail ("missing " ++ name ++ " for descriptor " ++ show fd)

processId, mountId :: Fd -> IO String
processId = field "Pid:"
mountId = field "mnt_id:"

mountPoints :: IO [FilePath]
mountPoints = do
  entries <- lines <$> readFile' "/proc/self/mountinfo"
  pure [decode path | _ : _ : _ : _ : path : _ <- map words entries]
  where
    decode ('\\' : '0' : '4' : '0' : rest) = ' ' : decode rest
    decode ('\\' : '1' : '3' : '4' : rest) = '\\' : decode rest
    decode (c : cs) = c : decode cs
    decode [] = []

mounted, below :: FilePath -> IO Bool
mounted path = elem path <$> mountPoints
below path = any ((path ++ "/") `isPrefixOf`) <$> mountPoints
