-- The owner of a network namespace pins it in a private runtime
-- directory. Only the symlink in /run/netns is public.
module IDR.Common.NetworkNamespace (Pin (..), available, restore, create, remove) where

import Control.Monad (unless, when)
import IDR.Common.File (optionalFile, removeIfExists, touch)
import IDR.Common.Process (callChild)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.FilePath (takeDirectory)
import System.Posix.Files
  ( createSymbolicLink,
    deviceID,
    fileID,
    getFileStatus,
    getSymbolicLinkStatus,
    isSymbolicLink,
    readSymbolicLink,
    setFileMode,
  )

data Pin = Pin {path :: FilePath, publicName :: FilePath}

-- An interrupted setup or removal leaves an empty file instead of an nsfs mount.
available :: Pin -> IO Bool
available ns = do
  nsfs <- deviceID <$> getFileStatus "/proc/self/ns/net"
  maybe False ((== nsfs) . deviceID) <$> optionalFile (getFileStatus (path ns))

-- ip netns del follows the public symlink and unmounts its target.
-- Keep a private reference so repair restores the running namespace
-- even across a daemon restart.
reserve :: Pin -> FilePath
reserve ns = path ns ++ ".pin"

bind :: FilePath -> FilePath -> IO ()
bind source target = do
  touch target
  callChild "mount" ["--bind", source, target]

restore :: Pin -> IO Bool
restore ns = do
  primary <- available ns
  backup <- available (Pin (reserve ns) "")
  case (primary, backup) of
    (False, False) -> pure False
    (True, False) -> True <$ bind (path ns) (reserve ns)
    (False, True) -> True <$ bind (reserve ns) (path ns)
    (True, True) -> do
      mainId <- fileID <$> getFileStatus (path ns)
      savedId <- fileID <$> getFileStatus (reserve ns)
      unless (mainId == savedId) $ fail ("Conflicting namespace pins at " ++ path ns)
      pure True

-- Nothing: no public name. Just True: our symlink.
published :: Pin -> IO (Maybe Bool)
published ns = do
  status <- optionalFile (getSymbolicLinkStatus (publicName ns))
  case status of
    Just s | isSymbolicLink s -> Just . (== path ns) <$> readSymbolicLink (publicName ns)
    other -> pure (False <$ other)

create :: Pin -> IO ()
create ns = do
  pinned <- restore ns
  if pinned
    then pure ()
    else do
      let dir = takeDirectory (path ns)
      present <- doesDirectoryExist dir
      unless present $ createDirectoryIfMissing True dir >> setFileMode dir 0o700
      touch (path ns)
      callChild "unshare" ["--net=" ++ path ns, "ip", "link", "set", "dev", "lo", "up"]
      bind (path ns) (reserve ns)
  public <- published ns
  case public of
    Nothing -> do
      -- Match iproute2, which creates /run/netns world-readable.
      createDirectoryIfMissing True "/run/netns"
      setFileMode "/run/netns" 0o755
      createSymbolicLink (path ns) (publicName ns)
    Just True -> pure ()
    Just False -> fail ("Refusing to replace unrelated namespace " ++ publicName ns)

remove :: Pin -> IO ()
remove ns = do
  public <- published ns
  when (public == Just True) $ removeIfExists (publicName ns)
  let unpin name = do
        pinned <- available (Pin name "")
        when pinned $ callChild "umount" ["--lazy", name]
        removeIfExists name
  unpin (path ns)
  unpin (reserve ns)
