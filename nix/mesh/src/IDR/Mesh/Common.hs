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
    Slots,
    newSlots,
    withSlot,
    trySync,
    describe,
    logLine,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, tryTakeMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar)
import Control.Exception (bracket)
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

-- Include waiters in the reference count. A runtime namespace name can
-- disappear forever once the last request releases it.
newtype Locks = Locks (MVar (Map String (Int, MVar ())))

newLocks :: IO Locks
newLocks = Locks <$> newMVar Map.empty

withNamedLock :: Locks -> String -> IO a -> IO a
withNamedLock (Locks locks) name action =
  bracket acquire release (\lock -> withMVar lock (const action))
  where
    acquire = modifyMVar locks $ \held -> do
      (refs, lock) <- maybe ((0,) <$> newMVar ()) pure (Map.lookup name held)
      pure (Map.insert name (refs + 1, lock) held, lock)
    release _ = modifyMVar locks $ \held -> do
      let dropRef (n, lock) = if n <= 1 then Nothing else Just (n - 1, lock)
      pure (Map.update dropRef name held, ())

-- How much work of one kind runs at once. A burst beyond it waits here
-- instead of exhausting every deadline together and starting over.
newtype Slots = Slots (TVar Int)

newSlots :: IO Slots
newSlots = Slots <$> newTVarIO 8

-- The action can give its slot back before it ends.
withSlot :: Slots -> (IO () -> IO a) -> IO a
withSlot (Slots free) action = bracket acquire giveBack (action . giveBack)
  where
    acquire = atomically (readTVar free >>= check . (> 0) >> modifyTVar' free (subtract 1)) >> newMVar ()
    giveBack held = tryTakeMVar held >>= mapM_ (const (atomically (modifyTVar' free (+ 1))))
