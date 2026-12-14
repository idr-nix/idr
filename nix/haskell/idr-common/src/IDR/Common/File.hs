-- Files that idr's programs read and replace. A program writes in place only
-- in a private directory: one that nobody but root or its own user can
-- change, so nobody can swap its temporary file, or plant a link for it to
-- follow or a file for it to take ownership from. Into a directory that
-- others may write too, it only renames a file that it finished in a private
-- directory.
module IDR.Common.File
  ( Private,
    setAccessMode,
    private,
    PrivateFile,
    privateFile,
    Durability (..),
    write,
    handOff,
    syncPath,
    optionalFile,
    listIfPresent,
    readOptionalFile,
    readRegularFile,
    removeIfExists,
    touch,
  )
where

import Control.Exception (bracket, bracketOnError, finally)
import Control.Monad (unless, when)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word64)
import Foreign.C.Error (Errno (..), eNOENT)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.File.Acl (setAccessMode)
import Numeric (showHex)
import System.Directory (listDirectory, removeFile, renameFile)
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose)
import System.IO.Error (catchIOError, isAlreadyExistsError, isDoesNotExistError)
import System.Posix.Files
import System.Posix.IO
import System.Posix.Types (Fd, FileMode)
import System.Posix.Unistd (fileSynchronise)
import System.Posix.User (getEffectiveUserID)
import System.Random (randomIO)

-- A directory that only root or this program's user owns, and that neither
-- its group nor others may write. With an access ACL, the group bits are its
-- mask, so they also cover named entries.
newtype Private = Private FilePath

-- Fails for any other directory.
private :: FilePath -> IO Private
private directory = do
  status <- getFileStatus directory
  self <- getEffectiveUserID
  unless (isDirectory status) $ fail (directory ++ " is not a directory")
  unless (fileOwner status `elem` [0, self] && fileMode status .&. 0o022 == 0) $
    fail (directory ++ ": other users can change this directory, so nothing is written in place there")
  pure (Private directory)

-- A file in a private directory.
data PrivateFile = PrivateFile Private FilePath

privateFile :: FilePath -> IO PrivateFile
privateFile path = (`PrivateFile` path) <$> private (takeDirectory path)

-- A durable replacement also survives a crash: the data reaches the disk
-- before the rename, and the rename before the write returns.
data Durability = Atomic | Durable

-- Replaces the file at once: existing readers keep the old inode, new readers
-- see the complete new file. With a mode, the file gets exactly that mode and
-- a plain ACL, and belongs to the writer; without one, it keeps the previous
-- file's owner, ACL and mode, and a new file gets the default mode.
write :: Durability -> Maybe FileMode -> PrivateFile -> ByteString -> IO ()
write durability mode (PrivateFile (Private directory) path) contents =
  bracket (optionalFile (openFd path ReadOnly flags)) (mapM_ closeFd) $ \source -> do
    previous <- traverse getFdStatus source
    for_ previous $ \status ->
      unless (isRegularFile status) $
        fail ("Expected a regular file at " ++ path)
    let newMode = if isJust mode || isJust previous then 0o600 else 0o666
        permissions fd = case (mode, previous) of
          (Just bits, _) -> setAccessMode Nothing fd bits
          (Nothing, Just old) -> do
            fresh <- getFdStatus fd
            when (fileOwner fresh /= fileOwner old || fileGroup fresh /= fileGroup old) $
              setFdOwnerAndGroup fd (fileOwner old) (fileGroup old)
            setAccessMode source fd (fileMode old .&. 0o7777)
          (Nothing, Nothing) -> pure ()
    writeTemporary directory newMode contents permissions durable $ \name ->
      renameFile name path
    when durable (syncPath directory)
  where
    flags = defaultFileFlags {cloexec = True, nofollow = True, nonBlock = True}
    durable = case durability of
      Atomic -> False
      Durable -> True

-- Writes the file in the private directory, then renames it to the target,
-- which may be in a directory that others write too, as where an
-- unprivileged program picks files up. Nothing is written in place there, and
-- whatever the target's entry was, a file or a link, is replaced, never
-- followed or inherited from. Both directories are on one filesystem, and
-- only the writer may enter the private one.
handOff :: Private -> FileMode -> FilePath -> ByteString -> IO ()
handOff (Private directory) mode target contents = do
  -- The file has its final mode before it leaves: nobody else may see it here.
  status <- getFileStatus directory
  unless (fileMode status .&. 0o077 == 0) $
    fail (directory ++ ": others can read this directory, so no file is handed over from there")
  writeTemporary directory 0o600 contents (\fd -> setAccessMode Nothing fd mode) False $ \name ->
    renameFile name target

-- A new file in the directory, written, given its permissions and closed,
-- before the action takes it away; removed if anything fails.
writeTemporary :: FilePath -> FileMode -> ByteString -> (Fd -> IO ()) -> Bool -> (FilePath -> IO ()) -> IO ()
writeTemporary directory mode contents permissions durable finish =
  bracketOnError open (discard hClose) $ \(name, handle) -> do
    BS.hPut handle contents
    -- Converting back to an fd flushes the data before setting ownership,
    -- access ACL and mode. A write could otherwise clear set-id bits.
    bracket (handleToFd handle) closeFd $ \fd ->
      permissions fd >> when durable (fileSynchronise fd)
    finish name
  where
    open = bracketOnError (newTemporary directory mode) (discard closeFd) $ \(name, fd) -> do
      handle <- fdToHandle fd
      pure (name, handle)
    discard close (name, resource) = close resource `finally` removeIfExists name

newTemporary :: FilePath -> FileMode -> IO (FilePath, Fd)
newTemporary directory mode = do
  suffix <- randomIO :: IO Word64
  let name = directory </> (".idr-save-" ++ showHex suffix "")
      flags = defaultFileFlags {exclusive = True, cloexec = True, creat = Just mode}
      create = (,) name <$> openFd name WriteOnly flags
  create `catchIOError` \err ->
    if isAlreadyExistsError err then newTemporary directory mode else ioError err

-- Syncs a file or directory to disk.
syncPath :: FilePath -> IO ()
syncPath path =
  bracket (openFd path ReadOnly defaultFileFlags {cloexec = True}) closeFd fileSynchronise

-- Nothing when there is no such file; anything else at the path, as a socket,
-- is an error.
optionalFile :: IO a -> IO (Maybe a)
optionalFile action =
  (Just <$> action) `catchIOError` \err ->
    if ioe_errno err == Just missing then pure Nothing else ioError err
  where
    Errno missing = eNOENT

listIfPresent :: FilePath -> IO [FilePath]
listIfPresent directory = fromMaybe [] <$> optionalFile (listDirectory directory)

removeIfExists :: FilePath -> IO ()
removeIfExists path =
  removeFile path `catchIOError` \err -> unless (isDoesNotExistError err) $ do
    -- Linux can return EROFS even for a missing marker on a read-only mount.
    entry <- optionalFile (getSymbolicLinkStatus path)
    when (isJust entry) (ioError err)

-- A regular file, never waiting for a reader as a FIFO would.
touch :: FilePath -> IO ()
touch path =
  bracket
    (openFd path WriteOnly defaultFileFlags {creat = Just 0o666, cloexec = True, nofollow = True, nonBlock = True})
    closeFd
    $ \fd -> do
      status <- getFdStatus fd
      unless (isRegularFile status) $ fail ("Expected a regular file at " ++ path)
      touchFd fd

-- Open without following a symlink. O_NONBLOCK lets us reject a FIFO before
-- reading it, even when there is no writer on the other end.
readOptionalFile :: FilePath -> IO (Maybe ByteString)
readOptionalFile = optionalFile . readRegular True

-- Configured credential paths may be symlinks to versioned secrets.
readRegularFile :: FilePath -> IO ByteString
readRegularFile = readRegular False

readRegular :: Bool -> FilePath -> IO ByteString
readRegular noFollow path = do
  let flags = defaultFileFlags {cloexec = True, nofollow = noFollow, nonBlock = True}
      openRegular = bracketOnError (openFd path ReadOnly flags) closeFd $ \fd -> do
        status <- getFdStatus fd
        unless (isRegularFile status) $ fail ("Expected a regular file at " ++ path)
        fdToHandle fd
  bracket openRegular hClose BS.hGetContents
