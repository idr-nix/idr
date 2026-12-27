{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Follows a log file that a service writes, and writes each line that the
-- file gains to standard output, which journald keeps as this unit's journal:
-- the source that claims the unit takes the lines as its own. Every line
-- that goes out starts with a priority for journald: the file's lines are
-- info, the follower's own messages notice or warning.
--
-- It runs as root with CAP_DAC_READ_SEARCH alone, to read files in services'
-- private directories, and reads nothing that the owner of the file's
-- directory could not read itself. It opens the file without following a
-- link and without waiting for a writer, and reads it only when the open file
-- is a regular file of that owner, in a directory that nobody else may
-- change: whatever is renamed into place there, a file of the owner is one
-- that the owner may read, and a hard link to another user's file belongs to
-- that user. The checks are made on the open file, as a file renamed into
-- place between a check of the path and the opening would escape them.
--
-- A file that was renamed away or removed is read until it stops growing,
-- then the file in its place from its start; a file that shrank, as with
-- copytruncate, from its start again. The position after the last line that
-- went out is saved after every round and kept over reboots, so a restart
-- repeats lines only when the follower dies between writing them and saving,
-- and loses the rest of a file that was replaced while it was down. A file
-- that shrank while it was down is read from its end: a power loss takes the
-- last lines of a file whose position was saved, and from its start every
-- line before them would go out again. This skips what was written after a
-- copytruncate while the follower was down. The position names the file by
-- its inode alone, as the device number of a file system may change at a
-- reboot: ZFS assigns one in the order of mounting.
module Main (main) where

import Control.Concurrent.MVar (MVar, newEmptyMVar, readMVar, tryPutMVar, tryReadMVar)
import Control.Exception (bracketOnError, try)
import Control.Monad (unless, void)
import Data.Aeson (FromJSON (parseJSON), ToJSON (toJSON), object, withObject, (.:), (.=))
import Data.Bifunctor (first)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.Foldable (for_)
import Data.Maybe (isJust, isNothing)
import Foreign.C.Error (Errno (..), eLOOP, eNOENT, eNOTDIR)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.File (Durability (Atomic), optionalFile, privateFile, write)
import IDR.Common.Log (logLine)
import IDR.Common.State (Held (..), encodeState, readHeld)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath (takeDirectory)
import System.IO (BufferMode (BlockBuffering), SeekMode (AbsoluteSeek), hFlush, hSetBinaryMode, hSetBuffering, stdout)
import System.Posix.Files
import System.Posix.IO
import System.Posix.Signals (Handler (Catch), installHandler, sigINT, sigTERM)
import System.Posix.Types (Fd)
import System.Timeout (timeout)

-- The format of the saved position.
version :: Int
version = 2

-- journald's default LineMax, which counts the priority: a longer line goes
-- out in pieces, each with its priority, as journald would cut it and take
-- the start of the next piece for a priority.
lineMax :: Int
lineMax = 48 * 1024

-- The priority of the file's lines. journald strips exactly one, so a line
-- of the file that starts with a priority keeps it as text.
info :: ByteString
info = "<6>"

chunk :: Int
chunk = 64 * 1024

-- What a round reads at most before it looks at the path again.
budget :: Int
budget = 16 * 1024 * 1024

data Severity = Notice | Warning deriving (Eq)

-- A message of the follower's own.
type Report = (Severity, String)

say :: Report -> IO ()
say (severity, message) = logLine (priority ++ message)
  where
    priority = case severity of
      Notice -> "<5>"
      Warning -> "<4>"

-- A file by its inode, which it keeps when it is renamed.
newtype Identity = Identity Integer deriving (Eq)

identityOf :: FileStatus -> Identity
identityOf status = Identity (fromIntegral (fileID status))

-- A file, and the position after its last byte that went out.
data Mark = Mark Identity Integer deriving (Eq)

-- Saved after each round: the file being read, or none, so that a file that
-- appears later is read from its start.
newtype Saved = Saved (Maybe Mark) deriving (Eq)

instance ToJSON Saved where
  toJSON (Saved mark) = object ["file" .= fmap fields mark]
    where
      fields (Mark (Identity inode) offset) = object ["inode" .= inode, "offset" .= offset]

instance FromJSON Saved where
  parseJSON = withObject "position" $ \o -> Saved <$> (o .: "file" >>= traverse mark)
    where
      mark = withObject "file" $ \f -> Mark <$> (Identity <$> f .: "inode") <*> f .: "offset"

-- Where the next file that opens is read from.
data Start
  = -- Nothing saved: the follower has not run here before. What a file holds
    -- already was written before it; a file that appears later is new.
    New
  | -- A position that cannot be read, as one of another format: the
    -- follower ran before, and a file may have been there all along without
    -- being at its path, as in a service's state directory before the
    -- service starts. Losing what was written while the follower was down
    -- does less harm than repeating a whole file, so it is read from its end.
    Unknown
  | -- The saved file from the saved position, any other from its start.
    After (Maybe Mark)

data Followed = Followed
  { descriptor :: Fd,
    identity :: Identity,
    -- The position after the last byte that went out.
    sent :: Integer,
    -- Read past it: the start of a line that has no end yet.
    pending :: ByteString
  }

data Phase = Waiting Start | Following Followed

-- What is saved; nothing before the follower has a position.
position :: Phase -> Maybe Saved
position = \case
  Following followed -> Just (Saved (Just (Mark (identity followed) (sent followed))))
  Waiting (After mark) -> Just (Saved mark)
  Waiting _ -> Nothing

main :: IO ()
main =
  getArgs >>= \case
    [file, state] -> do
      hSetBinaryMode stdout True
      hSetBuffering stdout (BlockBuffering Nothing)
      stop <- newEmptyMVar
      for_ [sigTERM, sigINT] $ \signal ->
        installHandler signal (Catch (void (tryPutMVar stop ()))) Nothing
      start <-
        readHeld version parseJSON state >>= \case
          Absent -> pure New
          Held (Saved mark) -> pure (After mark)
          Unusable reason -> Unknown <$ say (Warning, state ++ ": ignored, so the file is read from its end: " ++ reason)
      follow file state stop (Waiting start)
    _ -> die "usage: idr-telemetry-follow FILE POSITION"

follow :: FilePath -> FilePath -> MVar () -> Phase -> IO ()
follow file state stop = loop Nothing Nothing
  where
    loop saved reported phase = do
      (phase', report, more) <- step file phase
      reported' <- case report of
        Just (severity, message) | report /= reported -> report <$ say (severity, file ++ ": " ++ message)
        _ -> pure reported
      saved' <- save saved phase'
      stopping <-
        if more
          then isJust <$> tryReadMVar stop
          else isJust <$> timeout 1000000 (readMVar stop)
      if stopping
        then do
          -- A last round takes what the service wrote as it stopped.
          (phase'', _, _) <- step file phase'
          void (save saved' phase'')
        else loop saved' reported' phase'
    save saved phase = case position phase of
      Just current | Just current /= saved -> do
        target <- privateFile state
        write Atomic Nothing target (encodeState version current)
        pure (Just current)
      _ -> pure saved

-- One round: open the file if none is open, or read what it gained and look
-- whether another file has taken its place. Says what to report, and
-- whether to go on at once.
step :: FilePath -> Phase -> IO (Phase, Maybe Report, Bool)
step file = \case
  Following followed -> do
    (read', got, more) <- drain followed
    if more
      then pure (Following read', Nothing, True)
      else do
        (next, report) <- settle file read' got
        pure (next, report, False)
  Waiting start ->
    open file >>= \case
      Left reason -> pure (Waiting (opened start), Just reason, False)
      Right (fd, status) -> do
        let size = toInteger (fileSize status)
            here = identityOf status
            from = case start of
              After (Just (Mark saved offset)) | saved == here -> min offset size
              After _ -> 0
              _ -> size
        _ <- fdSeek fd AbsoluteSeek (fromInteger from)
        -- Reported before the first line goes out.
        pure (Following (Followed fd here from ""), Just (Notice, "following from byte " ++ show from), True)
  where
    -- A file that is absent at the first round appears later: it is new.
    opened = \case
      New -> After Nothing
      other -> other

-- The file, opened when it is one to read; otherwise why not.
open :: FilePath -> IO (Either Report (Fd, FileStatus))
open file =
  try (openFd file ReadOnly defaultFileFlags {nofollow = True, nonBlock = True, cloexec = True, noctty = True}) >>= \case
    Left err
      | errno err `elem` map Just [eNOENT, eNOTDIR] -> pure (Left absent)
      | errno err == Just eLOOP -> pure (Left (Warning, "a symbolic link, which is not followed"))
      | otherwise -> pure (Left (Warning, "not readable: " ++ show err))
    Right fd -> bracketOnError (pure fd) closeFd $ \_ -> do
      status <- getFdStatus fd
      directory <- optionalFile (getFileStatus (takeDirectory file))
      let refusal = case directory of
            _ | not (isRegularFile status) -> Just (Warning, "not a regular file, which is not read")
            Nothing -> Just absent
            Just owner
              | fileOwner status /= fileOwner owner ->
                  Just (Warning, "owned by user " ++ show (fileOwner status) ++ ", its directory by user " ++ show (fileOwner owner) ++ ": not read")
              | fileMode owner .&. 0o022 /= 0 ->
                  Just (Warning, "in a directory that others than its owner may change: not read")
              | otherwise -> Nothing
      case refusal of
        Just reason -> Left reason <$ closeFd fd
        Nothing -> pure (Right (fd, status))
  where
    errno = fmap Errno . ioe_errno
    absent = (Notice, "absent")

-- Reads to the end of the file or of the round's budget, and writes out the
-- lines.
drain :: Followed -> IO (Followed, Int, Bool)
drain = go 0
  where
    go got followed
      | got >= budget = pure (followed, got, True)
      | otherwise = do
          bytes <- createAndTrim chunk $ \buffer -> fromIntegral <$> fdReadBuf (descriptor followed) buffer (fromIntegral chunk)
          if BS.null bytes
            then pure (followed, got, False)
            else emit followed bytes >>= go (got + BS.length bytes)

-- Writes out every line that has its end, and the start of a line without
-- one once it fills a line of journald.
emit :: Followed -> ByteString -> IO Followed
emit followed bytes = do
  let buffer = pending followed <> bytes
      (complete, rest) = split buffer
  output (BS.concat (concatMap (\line -> [info, line, "\n"]) complete))
  pure followed {sent = sent followed + toInteger (BS.length buffer - BS.length rest), pending = rest}
  where
    width = lineMax - BS.length info
    split buffer = case BS.elemIndex 10 (BS.take (width + 1) buffer) of
      Just end -> first (BS.take end buffer :) (split (BS.drop (end + 1) buffer))
      Nothing
        | BS.length buffer > width -> first (BS.take width buffer :) (split (BS.drop width buffer))
        | otherwise -> ([], buffer)

-- The last line of a file that is left, which has no end.
flush :: Followed -> IO Followed
flush followed = do
  unless (BS.null (pending followed)) $ output (info <> pending followed <> "\n")
  pure followed {sent = sent followed + toInteger (BS.length (pending followed)), pending = ""}

output :: ByteString -> IO ()
output bytes = unless (BS.null bytes) (BS.hPut stdout bytes >> hFlush stdout)

-- After reading to the end: the file is still at the path, maybe truncated,
-- or another file has taken its place, or none.
settle :: FilePath -> Followed -> Int -> IO (Phase, Maybe Report)
settle file followed got = do
  status <- getFdStatus (descriptor followed)
  atPath <- optionalFile (getSymbolicLinkStatus file)
  let readTo = sent followed + toInteger (BS.length (pending followed))
  if fmap identityOf atPath == Just (identity followed)
    then
      if toInteger (fileSize status) < readTo
        then do
          flushed <- flush followed
          _ <- fdSeek (descriptor followed) AbsoluteSeek 0
          pure (Following flushed {sent = 0}, Just (Notice, "truncated, read from its start again"))
        else pure (Following followed, Nothing)
    else
      -- Its writer may write on until it reopens the path; a file renamed
      -- away with nothing in its place yet may still be written to.
      if got > 0 || (isNothing atPath && linkCount status > 0)
        then pure (Following followed, Nothing)
        else do
          _ <- flush followed
          closeFd (descriptor followed)
          pure (Waiting (After Nothing), Nothing)
