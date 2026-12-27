-- A SIP gateway's records of calls: uploads its complete CDR files, captures
-- and recordings to a remote, publishes the recording daemon's finished
-- recordings where the uploader and people find them, and captures the
-- calls' media.
module IDR.Sip.Records
  ( upload,
    record,
    finished,
    recover,
    capture,
  )
where

import Control.Monad (filterM, forM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), eitherDecodeFileStrict', withObject, (.:))
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit)
import Data.List (dropWhileEnd, isSuffixOf, sortOn)
import Data.Ord (Down (..))
import Data.Time.Clock.POSIX (getPOSIXTime)
import Foreign.C.Error (eEXIST, getErrno, throwErrnoPath)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CUInt (..))
import IDR.Common.File (removeIfExists)
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (filterBytes, limitDescriptors)
import System.Directory (createDirectoryIfMissing, doesPathExist, getCurrentDirectory, listDirectory, removeDirectory, renameFile)
import System.Environment (getEnv, getEnvironment, setEnv)
import System.Exit (ExitCode (..))
import System.FilePath (dropExtension, joinPath, makeRelative, splitDirectories, takeDirectory, takeExtension, takeFileName, (<.>), (</>))
import System.Posix.Files (fileGroup, fileSize, getFileStatus, getSymbolicLinkStatus, isDirectory, isRegularFile, modificationTimeHiRes, setFileMode, setOwnerAndGroup)
import System.Posix.Process (executeFile)
import System.Posix.Resource (Resource (ResourceOpenFiles), getResourceLimit, setResourceLimit)
import System.Posix.Unistd (getSystemID, nodeName)
import System.Process (CreateProcess (env), proc, readCreateProcessWithExitCode)

data Entry = Entry {path :: FilePath, file :: Bool, size :: Integer, modified :: Double}

-- Everything below a directory, which may be missing.
below :: FilePath -> IO [Entry]
below directory = do
  names <- either (const []) id <$> trySync (listDirectory directory)
  fmap concat . forM names $ \name -> do
    let entry = directory </> name
    found <- trySync (getSymbolicLinkStatus entry)
    case found of
      Left _ -> pure []
      Right status
        | isDirectory status -> (Entry entry False 0 0 :) <$> below entry
        | otherwise -> pure [Entry entry (isRegularFile status) (fromIntegral (fileSize status)) (realToFrac (modificationTimeHiRes status))]

-- Removes the empty directories below a root, deepest first.
prune :: FilePath -> IO ()
prune root = do
  entries <- below root
  let directories = sortOn (Down . length) [path entry | entry <- entries, not (file entry)]
  directories' <- filterM (fmap (either (const False) isDirectory) . trySync . getSymbolicLinkStatus) directories
  -- Only an empty one goes.
  forM_ directories' (void . trySync . removeDirectory)

data Upload = Upload
  { directory :: FilePath,
    minAge :: Double,
    drop' :: [String],
    unit :: String,
    remotePath :: String,
    credentials :: [String]
  }

instance FromJSON Upload where
  parseJSON = withObject "upload" $ \o ->
    Upload <$> o .: "directory" <*> o .: "minAge" <*> o .: "drop" <*> o .: "unit" <*> o .: "path" <*> o .: "credentials"

-- Uploads the complete files of a directory to a remote with rclone, which
-- removes each file that it uploaded and leaves the others for the next run.
--
-- The settings are a JSON file: directory; minAge, the seconds that a file
-- stays unchanged once complete; drop, endings of the names of complete
-- files that go without upload, as do empty ones; unit, the gateway's; path,
-- in the remote `records`, which the unit's environment configures; and
-- credentials, the rclone variables whose values the uploader reads from the
-- files of the same names in $CREDENTIALS_DIRECTORY. Files go to
-- <path>/<host name>/<unit>/<path in directory>, unique to this gateway.
upload :: FilePath -> IO ()
upload settings = do
  limitDescriptors
  to <- eitherDecodeFileStrict' settings >>= either fail pure
  time <- realToFrac <$> getPOSIXTime
  complete <- filter (\entry -> file entry && time - modified entry >= minAge to) <$> below (directory to)
  let dropped entry = size entry == 0 || any (`isSuffixOf` path entry) (drop' to)
  forM_ (filter dropped complete) (removeIfExists . path)
  let kept = filter (not . dropped) complete
  unless (null kept) $ do
    secretEnv <- forM (credentials to) $ \variable -> do
      credentialDir <- getEnv "CREDENTIALS_DIRECTORY"
      value <- readFile (credentialDir </> variable)
      pure (variable, dropWhileEnd (`elem` ("\r\n" :: String)) value)
    host <- nodeName <$> getSystemID
    inherited <- getEnvironment
    let list = unlines [makeRelative (directory to) (path entry) | entry <- kept]
        destination = "records:" ++ (remotePath to </> host </> unit to)
        rclone = (proc "rclone" ["move", directory to, destination, "--files-from-raw", "-", "--no-traverse"]) {env = Just (secretEnv ++ filter ((`notElem` credentials to) . fst) inherited)}
    (status, output, errors) <- readCreateProcessWithExitCode rclone list
    logLine' (output ++ errors)
    when (status /= ExitSuccess) $ fail ("rclone failed (" ++ show status ++ ")")
    prune (directory to)
  where
    logLine' text = unless (null text) (logLine (dropWhileEnd (== '\n') text))

-- An absolute path without `.` and `..`, which follows no link.
expand :: FilePath -> IO FilePath
expand written = do
  current <- getCurrentDirectory
  pure (joinPath (foldl step [] (splitDirectories (current </> written))))
  where
    step parts "." = parts
    step parts ".." = if length parts > 1 then init parts else parts
    step parts part = parts ++ [part]

-- A path in the directory for a file, at its path below `from`, without the
-- recording daemon's ~<seconds><microseconds> before its extension, which
-- kept it apart in .partial, and that no file has: a recording of the same
-- name stays, and this one gets -1, -2 and so on. Nothing for a file outside
-- `from`.
target :: FilePath -> FilePath -> FilePath -> IO (Maybe FilePath)
target to from recording = do
  absolute <- splitDirectories <$> expand recording
  root <- splitDirectories <$> expand from
  case splitAt (length root) absolute of
    (start, relative@(_ : _)) | start == root -> do
      let written = joinPath relative
          name = takeFileName written
          -- A hidden file's name is no extension.
          (stem, extension) = if '.' `elem` drop 1 name then (dropExtension name, takeExtension name) else (name, "")
          base = to </> takeDirectory written </> unstamped stem
          free candidate copy = do
            taken <- doesPathExist candidate
            if taken then free (base ++ "-" ++ show copy ++ extension) (copy + 1 :: Int) else pure candidate
      Just <$> free (base ++ extension) 1
    _ -> do
      logLine (recording ++ " is not in " ++ from)
      pure Nothing
  where
    unstamped stem = case splitAt (length stem - 9) stem of
      (rest, '~' : digits) | length digits == 8, all isDigit digits -> rest
      _ -> stem

-- Moves a file to a path that no file has, at once; one that has gained a
-- file since keeps it, and the file stays where it is.
move :: FilePath -> FilePath -> IO ()
move recording to = do
  createDirectoryIfMissing True (takeDirectory to)
  moved <- withCString recording $ \from -> withCString to $ \target -> renameat2 atCwd from atCwd target noReplace
  when (moved /= 0) $ do
    errno <- getErrno
    unless (errno == eEXIST) $ throwErrnoPath "rename" recording

-- renameat2(2) with RENAME_NOREPLACE, relative to the working directory.
foreign import ccall unsafe "renameat2" renameat2 :: CInt -> CString -> CInt -> CString -> CUInt -> IO CInt

atCwd :: CInt
atCwd = -100

noReplace :: CUInt
noReplace = 1

-- The next invocation may have a different UID. rtpengine creates its
-- subdirectories with mode 0700 and changing that mode clears setgid.
record :: FilePath -> FilePath -> FilePath -> IO ()
record root daemon config = do
  -- Recovery limits descriptors for ffmpeg. The daemon needs one per stream.
  limits <- getResourceLimit ResourceOpenFiles
  recover root
  setResourceLimit ResourceOpenFiles limits
  group <- fileGroup <$> getFileStatus root
  executeFile daemon False ["--config-file=" ++ config, "--output-chgrp=" ++ show group] Nothing

-- A rename preserves the source group and mode. Give the uploader read
-- access before the finished file appears in its directory.
finished :: FilePath -> FilePath -> IO ()
finished to recording = do
  present <- doesPathExist recording
  let ready = to </> "ready"
  when present $ do
    destination <- target ready (to </> ".partial") recording
    forM_ destination $ \name -> do
      group <- fileGroup <$> getFileStatus ready
      setOwnerAndGroup recording (-1) group
      setFileMode recording 0o640
      move recording name

-- A recording that the daemon did not finish, with the lengths in its header
-- as the file has them, in place; false when the file holds no audio that
-- ffmpeg reads.
repair :: FilePath -> IO Bool
repair recording = do
  let extension = takeExtension recording
      repaired = dropExtension recording <.> "repaired" ++ extension
      -- A WAV header of a recording that did not end tells no length.
      options = if extension == ".wav" then ["-ignore_length", "1"] else []
  (status, _, errors) <- filterBytes "ffmpeg" (["-nostdin", "-loglevel", "error", "-y"] ++ options ++ ["-i", recording, "-c", "copy", repaired]) BC.empty
  unless (BC.null errors) $ logLine ("ffmpeg on " ++ recording ++ ": " ++ BC.unpack (BC.strip errors))
  written <- trySync (getSymbolicLinkStatus repaired)
  let audio = status == ExitSuccess && either (const False) (\found -> fileSize found > 100) written
  if audio then renameFile repaired recording else removeIfExists repaired
  pure audio

-- Before the recording daemon starts and after it stops: what it left in
-- the directory's .partial, as when it stopped during calls, goes where
-- finished recordings go, repaired, or to its .unrepaired, which is not
-- uploaded. The calls go on in new recordings.
recover :: FilePath -> IO ()
recover to = do
  limitDescriptors
  let partial = to </> ".partial"
  createDirectoryIfMissing True partial
  left <- filter file <$> below partial
  forM_ left $ \entry -> do
    audio <- repair (path entry)
    if audio
      then finished to (path entry)
      else do
        aside <- target (to </> ".unrepaired") partial (path entry)
        forM_ aside $ \name -> do
          logLine (makeRelative to (path entry) ++ " was not repaired and goes to " ++ makeRelative to name)
          move (path entry) name
  prune partial

-- Captures the media on a range of ports in files of the directory that
-- start every `rotation` seconds, named after the time in UTC, and the start
-- of this capture, which a restart within the same second does not share.
capture :: FilePath -> Int -> Int -> Int -> IO ()
capture to rotation from last' = do
  createDirectoryIfMissing True to
  writer <- (floor :: Double -> Integer) . (* 1000) . realToFrac <$> getPOSIXTime
  setEnv "TZ" "UTC"
  executeFile "tcpdump" True ["-i", "any", "-p", "-n", "-U", "-s", "0", "-G", show rotation, "-w", to </> ("media-" ++ show writer ++ "-%Y-%m-%d--%H-%M-%S.pcap"), "udp", "portrange", show from ++ "-" ++ show last'] Nothing
