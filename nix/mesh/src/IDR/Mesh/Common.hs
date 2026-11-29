-- The mesh's file, state and process helpers, mostly from idr-common. Each
-- write replaces a file in a private directory; see IDR.Common.File.
module IDR.Mesh.Common
  ( atomicWrite,
    atomicWritePrivate,
    atomicWriteWithMode,
    durableWrite,
    syncPath,
    optionalFile,
    listIfPresent,
    readOptionalFile,
    readRegularFile,
    removeIfExists,
    touch,
    readJson,
    encodeState,
    readState,
    readStateWith,
    readSaved,
    decodeJson,
    readProcessJson,
    Locks,
    newLocks,
    withNamedLock,
    trySync,
    describe,
    logLine,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, withMVar)
import Control.Monad (unless)
import Data.Aeson (FromJSON)
import Data.ByteString (ByteString)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import IDR.Common.File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (ChildStderr (InheritStderr), readProcessBytes)
import IDR.Common.State (decodeJson, encodeState, readJson, readSaved, readState, readStateWith)
import System.Exit (ExitCode (..))
import System.Posix.Types (FileMode)

atomicWrite :: FilePath -> ByteString -> IO ()
atomicWrite = replace Atomic Nothing

atomicWritePrivate :: FilePath -> ByteString -> IO ()
atomicWritePrivate = atomicWriteWithMode 0o600

atomicWriteWithMode :: FileMode -> FilePath -> ByteString -> IO ()
atomicWriteWithMode = replace Atomic . Just

durableWrite :: Maybe FileMode -> FilePath -> ByteString -> IO ()
durableWrite = replace Durable

replace :: Durability -> Maybe FileMode -> FilePath -> ByteString -> IO ()
replace durability mode path contents = privateFile path >>= \file -> write durability mode file contents

readProcessJson :: (FromJSON a) => FilePath -> [String] -> IO a
readProcessJson program args = do
  (status, raw) <- readProcessBytes InheritStderr program args
  let command = unwords (program : args)
  unless (status == ExitSuccess) $ fail (command ++ " exited with " ++ show status)
  decodeJson command raw

-- One in-process lock per name, created on first use.
newtype Locks = Locks (MVar (Map String (MVar ())))

newLocks :: IO Locks
newLocks = Locks <$> newMVar Map.empty

withNamedLock :: Locks -> String -> IO a -> IO a
withNamedLock (Locks locks) name action = do
  lock <- modifyMVar locks $ \held -> case Map.lookup name held of
    Just lock -> pure (held, lock)
    Nothing -> do
      lock <- newMVar ()
      pure (Map.insert name lock held, lock)
  withMVar lock (const action)
