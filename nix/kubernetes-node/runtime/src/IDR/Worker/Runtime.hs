{-# LANGUAGE OverloadedStrings #-}

-- The runtime description: a machine-local file that host services read to
-- find a running worker's namespaces, IDs, slots and paths.
module IDR.Worker.Runtime
  ( Description (..),
    Live (..),
    describe,
    publish,
    withdrawDescription,
    readDescription,
    readDescriptionOf,
    runtimeFile,
    running,
    joining,
    unpin,
    unpinAll,
    isMountPoint,
    readUntrusted,
    startTime,
    alive,
    withLock,
    effectiveMaxPods,
    nodeName,
  )
where

import Control.Exception (bracket, bracketOnError)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.List (isPrefixOf, isSuffixOf, sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Foreign.C.Error (Errno (..), eNOENT, eSRCH)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.File (Durability (..), optionalFile, privateFile, removeIfExists, write)
import IDR.Worker.Linux (openNamespace, unmount)
import IDR.Worker.Ranges
import IDR.Worker.Settings
import IDR.Worker.Views (viewsRoot)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FileLock (SharedExclusive (..), withFileLock)
import System.FilePath ((</>))
import System.IO (hClose)
import System.IO.Error (catchIOError)
import System.Posix.Files (getFdStatus, isRegularFile, setFileMode)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, fdToHandle, openFd)
import System.Posix.Types (Fd, ProcessID)

-- A process, recognized after its PID was used again.
data Live = Live {initPid :: ProcessID, initStart :: Integer}

instance FromJSON Live where
  parseJSON = withObject "process" $ \o ->
    Live . fromIntegral <$> (o .: "pid" :: Parser Int) <*> o .: "startTime"

instance ToJSON Live where
  toJSON l = object ["pid" .= (fromIntegral (initPid l) :: Int), "startTime" .= initStart l]

data Description = Description
  { node :: Text,
    generation :: Text,
    live :: Maybe Live,
    exposed :: Integer,
    pods :: Integer,
    netns :: FilePath,
    layout :: Text,
    -- The map of the running user namespace, empty without one.
    mapped :: [Segment]
  }

instance FromJSON Description where
  parseJSON = withObject "description" $ \o -> do
    version <- o .: "version"
    if version /= (1 :: Int) then fail "unknown version" else pure ()
    ids <- o .: "ids"
    slots' <- ids .: "slots"
    Description
      <$> o .: "node"
      <*> o .: "generation"
      <*> o .: "init"
      <*> slots' .: "exposed"
      <*> slots' .: "maxPods"
      <*> (o .: "namespaces" >>= (.: "net"))
      <*> o .:? "layout" .!= ""
      <*> ids .: "map"

-- The IDs of the running namespaces. A larger reservation applies only to
-- the namespaces that the next drained start creates.
running :: Ids -> Description -> Ids
running ids d = if null (mapped d) then ids else ids {segments = mapped d}

describe :: Settings -> Ids -> Description -> Value
describe s ids d =
  object
    [ "version" .= (1 :: Int),
      "unit" .= unit s,
      "node" .= node d,
      "generation" .= generation d,
      "layout" .= layout d,
      "isolation" .= isolation s,
      "transport" .= transport s,
      "init" .= live d,
      "namespaces" .= object (("net" .= netns d) : ("mnt" .= fmap (namespaceOf "mnt") (live d)) : [Key.fromString kind .= pins kind | kind <- ["user", "pid", "ipc", "uts"]]),
      "ids"
        .= object
          [ "root" .= object ["uid" .= workerRoot ids, "gid" .= workerRoot ids],
            "map" .= (if userNamespace ids then segments ids else []),
            "slots"
              .= object
                [ "first" .= kubeletFirst ids,
                  "size" .= slotSize,
                  "reserved" .= reservedSlots ids,
                  "configured" .= configured ids,
                  "exposed" .= exposed d,
                  "maxPods" .= pods d
                ]
          ],
      "kubelet" .= kubelet s,
      "cri" .= cri s,
      "cni" .= cni s,
      "paths" .= object ["views" .= (if userNamespace ids then Just viewsRoot else Nothing), "devices" .= devices s]
    ]
  where
    pins kind = if userNamespace ids then Just (pinFile s kind) else Nothing

publish :: Settings -> Ids -> Description -> IO ()
publish s ids d = do
  createDirectoryIfMissing True runtimeRoot
  setFileMode runtimeRoot 0o755
  file <- privateFile (descriptionFile s)
  write Atomic (Just 0o644) file (BS.toStrict (encode (describe s ids d)) <> "\n")

withdrawDescription :: Settings -> IO ()
withdrawDescription s = removeIfExists (descriptionFile s)

readDescription :: Settings -> IO (Maybe Description)
readDescription = readDescriptionOf . unit

readDescriptionOf :: Text -> IO (Maybe Description)
readDescriptionOf name = do
  let file = runtimeFile name
  bytes <- optionalFile (BS.readFile file)
  forM bytes (either (fail . ((file ++ ": ") ++)) pure . eitherDecodeStrict')

namespaceOf :: String -> Live -> FilePath
namespaceOf kind l = "/proc/" ++ show (initPid l) ++ "/ns/" ++ kind

-- A namespace of the running init, checked after it was opened.
joining :: Live -> String -> (Fd -> IO a) -> IO a
joining l kind action =
  bracket (openNamespace (namespaceOf kind l)) closeFd $ \ns -> do
    still <- alive l
    unless still $ fail "the worker init is gone"
    action ns

isMountPoint :: FilePath -> IO Bool
isMountPoint path = do
  table <- B.readFile "/proc/self/mountinfo"
  let points = [B.unpack (ws !! 4) | l <- B.lines table, let ws = B.words l, length ws > 4]
  pure (concatMap (\c -> if c == ' ' then "\\040" else [c]) path `elem` points)

unpin :: FilePath -> IO ()
unpin file = do
  mounted <- isMountPoint file
  when mounted (unmount True file)
  removeIfExists file

unpinAll :: Text -> IO ()
unpinAll name = forM_ ["user", "pid", "ipc", "uts", "net"] $ \kind -> unpin (pinOf name kind)

-- A small file that the worker's root may have replaced by anything.
readUntrusted :: FilePath -> IO (Maybe BS.ByteString)
readUntrusted path = optionalFile $ do
  let flags = defaultFileFlags {cloexec = True, nofollow = True, nonBlock = True}
      regular = bracketOnError (openFd path ReadOnly flags) closeFd $ \fd -> do
        status <- getFdStatus fd
        unless (isRegularFile status) $ fail ("expected a regular file at " ++ path)
        fdToHandle fd
  bytes <- bracket regular hClose (`BS.hGet` (limit + 1))
  when (BS.length bytes > limit) $ fail (path ++ " is too large")
  pure bytes
  where
    limit = 65536

-- Field 22 of /proc/<pid>/stat, after the parenthesized command name.
-- Nothing for a process that exited, reaped or not.
startTime :: ProcessID -> IO (Maybe Integer)
startTime pid = do
  stat <-
    (Just <$> B.readFile ("/proc/" ++ show pid ++ "/stat")) `catchIOError` \e ->
      if ioe_errno e `elem` [Just n | Errno n <- [eNOENT, eSRCH]] then pure Nothing else ioError e
  pure $ do
    text <- stat
    -- Field 3, the state, comes first here.
    let fields = B.words (snd (B.breakEnd (== ')') text))
        -- A main thread that ended first is a zombie while others still run.
        ended = take 1 fields `elem` [["Z"], ["X"]] && fields !! 17 `elem` ["0", "1"]
    if length fields > 19 && not ended then fst <$> B.readInteger (fields !! 19) else Nothing

alive :: Live -> IO Bool
alive l = (== Just (initStart l)) <$> startTime (initPid l)

-- Serializes changes to a worker's namespaces, views and description.
-- Whoever can open the lock file can hold it, so it is in the private
-- directory of the pins.
withLock :: Settings -> IO a -> IO a
withLock s action = do
  let private = runtimeDir s </> "ns"
  createDirectoryIfMissing True private
  withFileLock (private </> "lock") Exclusive (const action)

-- maxPods after kubelet merges its configuration file and the drop-ins of
-- --config-dir in lexical order. Kubelet defaults 0 to 110.
effectiveMaxPods :: [String] -> IO Integer
effectiveMaxPods args = do
  let flag name = [drop (length name + 3) a | a <- args, ("--" ++ name ++ "=") `isPrefixOf` a]
  base <- case flag "config" of
    [path] -> readMaxPods path
    _ -> pure Nothing
  dropIns <- case flag "config-dir" of
    [dir] -> do
      names <- sort . filter (".conf" `isSuffixOf`) <$> listDirectory dir
      mapM (readMaxPods . (dir </>)) names
    _ -> pure []
  let value = foldl (\acc v -> fromMaybe acc v) (fromMaybe 0 base) dropIns
  pure (if value == 0 then 110 else value)
  where
    readMaxPods path = do
      bytes <- BS.readFile path
      case eitherDecodeStrict' bytes of
        Left e -> fail (path ++ ": " ++ e)
        Right (Object o) -> case KeyMap.lookup "maxPods" o of
          Nothing -> pure Nothing
          Just v -> either fail (pure . Just) (eitherDecodeStrict' (BS.toStrict (encode v)))
        Right _ -> fail (path ++ ": expected an object")

nodeName :: Settings -> IO Text
nodeName s = do
  bytes <- BS.readFile (identityFile s)
  case eitherDecodeStrict' bytes of
    Left e -> fail (identityFile s ++ ": " ++ e)
    Right (Object o) | Just (String n) <- KeyMap.lookup "nodeName" o -> pure n
    Right _ -> fail (identityFile s ++ ": missing nodeName")
