{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- The part that needs host root. It takes no decision about who may join the
-- mesh, but keeps every operation inside this worker's templates, sandboxes
-- and kubelet directory, whatever the manager or the worker asks for.
module Host (main) where

import Control.Concurrent (forkFinally, newQSem, signalQSem, threadDelay, waitQSem)
import Control.Concurrent.Async (concurrently_)
import Control.Concurrent.MVar
import Control.Exception (bracket, bracketOnError, finally)
import Control.Monad (filterM, forM_, unless, void, when)
import Data.Aeson hiding (Key)
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.Char (isAlphaNum, isAscii, isDigit)
import Data.Function (on)
import Data.List (isPrefixOf, nub, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Common.File (Durability (Atomic), listIfPresent, optionalFile, privateFile, removeIfExists, touch, write)
import IDR.Common.Log (describe, logLine)
import IDR.Common.Process (callChild, readChild)
import IDR.Common.State (encodeState, readJson, readSaved)
import IDR.Netlink (socketIn)
import Linux
import Network.Socket
import Protocol
import Settings
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getExecutablePath)
import System.FilePath (splitDirectories, takeDirectory, (<.>), (</>))
import System.IO (Handle, hClose, hSetBinaryMode)
import System.Posix.Directory (createDirectory, removeDirectory)
import System.Posix.Files hiding (touchFile)
import System.Posix.IO
import System.Posix.Process (getProcessID)
import System.Posix.Types (Fd (..), FileMode)
import System.Systemd.Daemon (getActivatedSocketsWithNames)

data Env = Env
  { settings :: Settings,
    locks :: MVar (Map.Map Text (MVar (), Int))
  }

main :: Settings -> IO ()
main settings = do
  env <- Env settings <$> newMVar Map.empty
  forM_ [records env, tombstones env] $ \directory -> do
    createDirectoryIfMissing True directory
    setFileMode directory 0o700
  sockets <- fromMaybe [] <$> getActivatedSocketsWithNames
  let named wanted = maybe (fail ("No socket named " ++ wanted)) pure (lookup wanted [(name, s) | (s, name) <- sockets])
  host <- named "host"
  del <- named "del"
  permits <- newQSem 64
  let spawn action = do
        waitQSem permits
        void (forkFinally action (\result -> signalQSem permits >> either (logLine . describe) pure result))
  concurrently_
    -- The socket's group is the manager's alone.
    (accepting host (const True) (\conn -> serveOne 75 conn (perform env) `finally` close conn) spawn)
    $ do
      found <- described env
      -- Its sockets admit any user. Only the worker and host root get here.
      withDirectory (settings.run </> "worker") $ \directory -> do
        changeOwner directory found.rootUID found.rootGID
        setFdMode directory 0o700
        -- The runtime finds the plugin by a path that updates do not change.
        here <- takeDirectory <$> getExecutablePath
        inDirectory (const (pure ())) 0o755 directory "bin" $ \bin -> do
          removeIfExists (handlePath bin "next")
          createSymbolicLink (here </> "idr-pod-mesh-cni") (handlePath bin "next")
          rename (handlePath bin "next") (handlePath bin "idr-pod-mesh-cni")
      let workerRoot uid = uid == 0 || uid == toInteger found.rootUID
      accepting del workerRoot (\conn -> serveOne 75 conn (\(Release sandbox) fds -> checkNone fds >> ((Null, []) <$ detach env sandbox)) `finally` close conn) spawn

-- The manager's socket starts this helper, also long before an enrolling
-- worker has namespaces. A description that cannot be read is a failure.
described :: Env -> IO Runtime
described env = optionalFile (locate env) >>= maybe (logLine "Waiting for the worker's namespaces" >> wait) pure
  where
    wait = threadDelay 1000000 >> optionalFile (locate env) >>= maybe wait pure

checkNone :: [Fd] -> IO ()
checkNone fds = unless (null fds) (fail "Unexpected descriptor")

perform :: Env -> HostRequest -> [Fd] -> IO (Value, [Fd])
perform env request fds = case (request, fds) of
  (Attach s, [netns]) -> none (attach env s netns)
  (Attach _, _) -> fail "An attachment needs one network namespace"
  (Connect ipv6, [Fd netns]) -> do
    sock <- socketIn ("/proc/self/fd" </> show netns) (if ipv6 then AF_INET6 else AF_INET) Stream defaultProtocol
    (Null,) . pure <$> release sock
  (Connect _, _) -> fail "A connection needs one network namespace"
  (_, _ : _) -> fail "Unexpected descriptor"
  (Detach sandbox, _) -> none (detach env sandbox)
  (Readiness sandbox state, _) -> none $ do
    unless (state `elem` ["unknown", "unready", "ready", "draining"]) (fail "Unknown readiness")
    _ <- known env sandbox
    control env ["readiness", T.unpack (keyOf env sandbox), T.unpack state]
  (Records, _) -> value =<< allRecords env
  (View sandbox, _) -> value =<< view env sandbox
  (Watch, _) -> do
    fd <- filterM doesDirectoryExist [viewDirectory, registeredDirectory, trustDirectory, takeDirectory env.settings.runtimeFile] >>= newWatch
    pure (Null, [fd])
  (Listen sandbox, _) -> (Null,) <$> listeners env sandbox
  (DialRuntime, _) -> bracketOnError (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
    found <- locate env
    connect sock (SockAddrUnix found.criSocket)
    (Null,) . pure <$> release sock
  (Identity, _) -> value =<< identity env
  (Project volume files bundle, _) -> value =<< serialized env (volumeName volume) (project env volume files bundle)
  (Adopt sandbox generation, _) -> none $ do
    _ <- known env sandbox
    control env ["adopt", T.unpack (keyOf env sandbox), T.unpack generation]
  (Generation, _) -> value . (\found -> found.generation) =<< locate env
  (Plugins, _) -> (Null,) <$> plugins env
  (Chained, _) -> value =<< chained env
  (Clear volume, _) -> none (serialized env (volumeName volume) (clear env volume))
  (ReadMounted mounted path, _) -> value =<< readMounted env mounted path
  (WatchMounted mounted, _) -> withMounted env mounted $ \directory -> do
    fd <- newWatch [handlePath directory "."]
    pure (Null, [fd])
  where
    none action = (Null, []) <$ action
    volumeName v = v.pod <> "/" <> v.volume
    value v = pure (toJSON v, [])

-- Attachments ----------------------------------------------------------------

records, tombstones :: Env -> FilePath
records env = env.settings.run </> "host/records"
tombstones env = env.settings.run </> "host/released"

recordFile :: Env -> Text -> FilePath
recordFile env sandbox = records env </> T.unpack sandbox <.> "json"

keyOf :: Env -> Text -> Text
keyOf env = attachmentKey env.settings.unit

validSandbox :: Text -> IO ()
validSandbox sandbox =
  unless (T.length sandbox == 64 && T.all (\c -> isDigit c || (c >= 'a' && c <= 'f')) sandbox) (fail "Invalid sandbox ID")

serialized :: Env -> Text -> IO a -> IO a
serialized env name action = bracket acquire free (\lock -> withMVar lock (const action))
  where
    acquire = modifyMVar env.locks $ \held -> do
      (lock, n) <- maybe ((,0) <$> newMVar ()) pure (Map.lookup name held)
      pure (Map.insert name (lock, n + 1) held, lock)
    free _ = modifyMVar_ env.locks (pure . Map.update (\(lock, n) -> if n <= 1 then Nothing else Just (lock, n - 1)) name)

control :: Env -> [String] -> IO ()
control env arguments = case env.settings.meshControl of
  program : fixed -> callChild program (fixed ++ arguments)
  [] -> fail "No mesh control command"

readRecord :: Env -> Text -> IO (Maybe Sandbox)
readRecord env sandbox = readSaved 1 (recordFile env sandbox)

known :: Env -> Text -> IO Sandbox
known env sandbox = validSandbox sandbox >> readRecord env sandbox >>= maybe (fail "Unknown sandbox") pure

allRecords :: Env -> IO [Sandbox]
allRecords env = do
  files <- listIfPresent (records env)
  catMaybes <$> mapM (readSaved 1 . (records env </>)) files

profileOf :: Env -> Sandbox -> IO String
profileOf env s = maybe (fail "Template is not on this worker") (pure . T.unpack . (.profile)) (Map.lookup s.template env.settings.templates)

attach :: Env -> Sandbox -> Fd -> IO ()
attach env s (Fd netns) = do
  validSandbox s.sandbox
  unless (isLabel s.label) (fail "Invalid instance name")
  profile <- profileOf env s
  serialized env s.sandbox $ do
    -- DEL can overtake an ADD whose caller was killed.
    gone <- fileExist (tombstones env </> T.unpack s.sandbox)
    when gone (fail "The sandbox was already removed")
    prior <- readRecord env s.sandbox
    unless (maybe True (== s) prior) (fail "The sandbox belongs to another Pod")
    privateFile (recordFile env s.sandbox) >>= \f -> write Atomic (Just 0o600) f (encodeState 1 s)
    self <- getProcessID
    control env ["attach", profile, T.unpack (keyOf env s.sandbox), "/proc" </> show self </> "fd" </> show netns, T.unpack s.label]

detach :: Env -> Text -> IO ()
detach env sandbox = do
  validSandbox sandbox
  serialized env sandbox $ do
    touch (tombstones env </> T.unpack sandbox)
    control env ["detach", T.unpack (keyOf env sandbox)]
    removeIfExists (recordFile env sandbox)
  now <- getCurrentTime
  old <- listIfPresent (tombstones env) >>= filterM (fmap (maybe False (\s -> diffUTCTime now (posixSecondsToUTCTime (modificationTimeHiRes s)) > 3600)) . optionalFile . getFileStatus . (tombstones env </>))
  mapM_ (removeIfExists . (tombstones env </>)) old

viewDirectory, registeredDirectory, trustDirectory :: FilePath
viewDirectory = "/run/idr-mesh-attachments/views"
registeredDirectory = "/run/idr-mesh-agent/registered"
trustDirectory = "/run/idr-mesh-attachments/trust"

meshName :: Env -> Sandbox -> IO String
meshName env s = (\profile -> "idr-attached-" ++ T.unpack (keyOf env s.sandbox) ++ "-" ++ profile) <$> profileOf env s

namespacePath :: Env -> Text -> IO FilePath
namespacePath env sandbox = do
  name <- known env sandbox >>= meshName env
  pure ("/run/idr-mesh-netns" </> name </> "namespace")

-- The installed peers, and whether the agent holds the registration of the
-- very instance whose address the view shows.
view :: Env -> Text -> IO Value
view env sandbox = do
  -- A template that left the configuration has no view any more, and its
  -- Pods may still run.
  record <- known env sandbox
  name <- if Map.member record.template env.settings.templates then meshName env record else pure "none"
  found <- readSaved 1 (viewDirectory </> T.unpack (keyOf env sandbox) <.> "json") :: IO (Maybe Object)
  instance' <- readSaved 1 (registeredDirectory </> name) :: IO (Maybe Text)
  let held = do
        ident <- instance'
        String own <- found >>= K.lookup "address"
        pure (T.concat (map (T.justifyRight 4 '0') (drop 6 (T.splitOn ":" own))) == ident)
  trust <- readTrust env sandbox
  pure (object ["view" .= found, "registered" .= (held == Just True), "trust" .= fmap snd trust])

-- The CA bundle that netd composed for this attachment, and what the manager
-- may know of it.
readTrust :: Env -> Text -> IO (Maybe (FilePath, Value))
readTrust env sandbox = do
  found <- readSaved 1 (trustDirectory </> T.unpack (keyOf env sandbox) <.> "json")
  pure $ do
    o <- found :: Maybe Object
    String directory <- K.lookup "directory" o
    pure (T.unpack directory, Object (K.insert "bundle" (String (T.takeWhileEnd (/= '/') directory)) (K.filterWithKey (\k _ -> k `elem` ["generation", "adopted", "missing", "certificates"]) o)))

-- DNS ------------------------------------------------------------------------

-- A Socket closes its descriptor once it is garbage.
release :: Socket -> IO Fd
release sock = Fd <$> socketToFd sock

-- The namespace itself, the listeners, then one unconnected upstream socket per address family.
-- Cilium translates Service addresses by the cgroup of a socket's creator.
listeners :: Env -> Text -> IO [Fd]
listeners env sandbox = do
  path <- namespacePath env sandbox
  local <- resolve env.settings.dns.address
  remote <- mapM resolve env.settings.dns.upstreams
  let families = [family | family <- [AF_INET, AF_INET6], family `elem` map addrFamily remote]
  -- A withdrawn Pod keeps its name server, which then outlives netd's pin.
  bracketOnError (openFd path ReadOnly defaultFileFlags {cloexec = True}) closeFd $ \netns@(Fd n) ->
    (netns :) <$> do
      let open kind family prepare = bracketOnError (socketIn ("/proc/self/fd" </> show n) family kind defaultProtocol) close (\s -> s <$ prepare s)
          -- With ReuseAddr on the UDP socket, a container could bind the
          -- address too and receive the queries.
          bound s = allowAnyAddress s >> bind s (addrAddress local)
      udp <- open Datagram (addrFamily local) bound
      flip (bracketOnError (open Stream (addrFamily local) (\s -> setSocketOption s ReuseAddr 1 >> bound s >> listen s 32))) (\tcp -> mapM release [udp, tcp] >>= \own -> (own ++) <$> mapM (\family -> open Datagram family (const (pure ())) >>= release) families) (\tcp -> close tcp >> close udp)
  where
    resolve ip = getAddrInfo (Just defaultHints {addrFlags = [AI_NUMERICHOST, AI_NUMERICSERV], addrSocketType = Datagram}) (Just (T.unpack ip)) (Just "53") >>= maybe (fail "Invalid DNS address") pure . firstOf
    firstOf found = case found of
      a : _ -> Just a
      [] -> Nothing

-- kubelet's files ------------------------------------------------------------

component :: Text -> Bool
component name =
  not (T.null name)
    && T.length name <= 253
    && name `notElem` [".", ".."]
    && not (".." `T.isPrefixOf` name)
    && T.all (\c -> isAscii c && (isAlphaNum c || c `elem` ("._~-" :: String))) name

checked :: [Text] -> IO ()
checked names = unless (all component names) (fail "Invalid file name")

withDirectory :: FilePath -> (Fd -> IO a) -> IO a
withDirectory path = bracket (openFd path ReadOnly defaultFileFlags {cloexec = True, directory = True}) closeFd

beneath :: Bool -> Bool -> Fd -> FilePath -> (Fd -> IO a) -> IO a
beneath follow directory base path = bracket (openBeneath follow directory base path) closeFd

volumeDirectory :: Text -> Text -> Text -> FilePath
volumeDirectory pod plugin volume = "pods" </> T.unpack pod </> "volumes" </> T.unpack plugin </> T.unpack volume

driverPlugin :: Text
driverPlugin = "kubernetes.io~csi"

locate :: Env -> IO Runtime
locate env = readJson env.settings.runtimeFile

inKubelet :: Env -> (Runtime -> Fd -> IO a) -> IO a
inKubelet env action = do
  found <- locate env
  withDirectory found.kubeletRoot (action found)

-- The worker's root owns this tree, so nothing here follows a symlink of its
-- making. The layout is kubelet's own for Secret volumes: one rename of
-- ..data replaces all files.
project :: Env -> Volume -> Map.Map Text Bytes -> Maybe Text -> IO (Maybe Value)
project env v files bundle = do
  checked [v.pod, v.volume]
  trust <- maybe (pure Nothing) (readTrust env) bundle
  certificates <- maybe (pure []) (collect . fst) trust
  let wanted = [(T.unpack path, bytes) | (path, Bytes bytes) <- Map.toList files] ++ certificates
      tops = nub (map (head' . splitDirectories . fst) wanted)
  checked (concatMap (map T.pack . splitDirectories . fst) wanted)
  inKubelet env $ \found root -> do
    let own fd = changeOwner fd found.rootUID found.rootGID
    parents <- optionalFile (openBeneath False True root (volumeDirectory v.pod driverPlugin v.volume))
    when (null parents && not (null wanted)) (fail "The volume is not published")
    -- Withdrawing from a volume that is gone has nothing left to do.
    forM_ parents $ \parent -> flip finally (closeFd parent) $ do
      ownVolume v parent
      inDirectory own 0o755 parent "mount" $ \base -> do
        old <- optionalFile (readSymbolicLink (handlePath base "..data"))
        same <- maybe (pure False) (unchanged base wanted) old
        current <- case old of
          Just name | same -> pure name
          _ -> do
            stamp <- getMonotonicTimeNSec
            let next = "..idr-" ++ show stamp
                staged = handlePath base "..data_tmp"
            inDirectory own 0o755 base next $ \directory -> do
              forM_ wanted $ \(path, bytes) -> place own directory (splitDirectories path) bytes
              syncHandle directory
            removeIfExists staged
            createSymbolicLink next staged
            next <$ rename staged (handlePath base "..data")
        -- An earlier attempt may have ended right after the rename.
        entries <- names base
        forM_ tops $ \name -> unless (name `elem` entries) (createSymbolicLink ("..data" </> name) (handlePath base name))
        forM_ entries $ \name -> do
          when (not (".." `isPrefixOf` name) && name `notElem` tops) (removeIfExists (handlePath base name))
          when ("..idr-" `isPrefixOf` name && name /= current) (removeTree base name)
        syncHandle base
  pure (snd <$> trust)
  where
    head' = foldr const "."

place :: (Fd -> IO ()) -> Fd -> [FilePath] -> B.ByteString -> IO ()
place own directory parts bytes = case parts of
  [] -> fail "Empty file name"
  [name] -> do
    fd <- openFd (handlePath directory name) WriteOnly defaultFileFlags {exclusive = True, creat = Just 0o444, nofollow = True, cloexec = True}
    withHandle fd $ \h -> B.hPut h bytes
    beneath False False directory name $ \file -> own file >> setFdMode file 0o444 >> syncHandle file
  name : rest -> inDirectory own 0o755 directory name $ \inner -> place own inner rest bytes

-- Creates the directory when it is missing. The unit's umask would take
-- rights away from the mode given to mkdir.
inDirectory :: (Fd -> IO ()) -> FileMode -> Fd -> FilePath -> (Fd -> IO a) -> IO a
inDirectory own mode base name action = do
  present <- exists (handlePath base name)
  unless present (createDirectory (handlePath base name) 0o700)
  beneath False True base name $ \inner -> do
    own inner >> setFdMode inner mode
    action inner

-- netd's immutable directory. Only host root can write there.
collect :: FilePath -> IO [(FilePath, B.ByteString)]
collect root = go ""
  where
    go path = do
      entries <- listIfPresent (root </> path)
      concat
        <$> mapM
          ( \name -> do
              let inner = if null path then name else path </> name
              directory <- doesDirectoryExist (root </> inner)
              if directory then go inner else (\b -> [(inner, b)]) <$> B.readFile (root </> inner)
          )
          entries

withHandle :: Fd -> (Handle -> IO a) -> IO a
withHandle fd action = bracket (fdToHandle fd) hClose (\h -> hSetBinaryMode h True >> action h)

exists :: FilePath -> IO Bool
exists path = isJust <$> optionalFile (getSymbolicLinkStatus path)

names :: Fd -> IO [FilePath]
names base = filter (`notElem` [".", ".."]) <$> listIfPresent (handlePath base ".")

unchanged :: Fd -> [(FilePath, B.ByteString)] -> FilePath -> IO Bool
unchanged base wanted old
  | '/' `elem` old = pure False
  | otherwise =
      optionalFile (openBeneath False True base old) >>= \case
        Nothing -> pure False
        Just fd -> flip finally (closeFd fd) $ do
          found <- tree fd ""
          if ((/=) `on` sort) found (map fst wanted)
            then pure False
            else and <$> mapM (\(path, bytes) -> beneath False False fd path (fmap (== bytes) . contents)) wanted
  where
    tree fd path = do
      entries <- names fd
      concat
        <$> mapM
          ( \name -> do
              let inner = if null path then name else path </> name
              status <- getSymbolicLinkStatus (handlePath fd name)
              if isDirectory status then beneath False True fd name (`tree` inner) else pure [inner]
          )
          entries

contents :: Fd -> IO B.ByteString
contents fd = do
  status <- getFdStatus fd
  unless (isRegularFile status) (fail "Not a regular file")
  copy <- dup fd
  withHandle copy $ \h -> do
    let most = 4 * 1024 * 1024
    bytes <- B.hGet h (most + 1)
    when (B.length bytes > most) (fail "File is too large")
    pure bytes

removeTree :: Fd -> FilePath -> IO ()
removeTree base name = do
  status <- optionalFile (getSymbolicLinkStatus (handlePath base name))
  forM_ status $ \s ->
    if isDirectory s
      then do
        beneath False True base name $ \inner -> names inner >>= mapM_ (removeTree inner)
        removeDirectory (handlePath base name)
      else removeIfExists (handlePath base name)

-- Another CSI driver can use the same name. Kubelet writes its record
-- before NodePublishVolume and removes it after NodeUnpublishVolume.
ownVolume :: Volume -> Fd -> IO ()
ownVolume v parent = do
  unless (v.volume == "idr-mesh" || "idr-mesh-" `T.isPrefixOf` v.volume) (fail "Foreign volume")
  record <- beneath False False parent "vol_data.json" (fmap decodeStrict' . contents)
  case record of
    Just o | K.lookup "driverName" o == Just (String "mesh.idr.io"), K.lookup "volumeLifecycleMode" o == Just (String "Ephemeral") -> pure ()
    _ -> fail "Not an inline volume of the mesh driver"

clear :: Env -> Volume -> IO ()
clear env v = do
  checked [v.pod, v.volume]
  inKubelet env $ \_ root -> do
    parent <- optionalFile (openBeneath False True root (volumeDirectory v.pod driverPlugin v.volume))
    forM_ parent $ \fd -> flip finally (closeFd fd) $ do
      ownVolume v fd
      removeTree fd "mount"

-- Kubelet finds the driver through these sockets. This fails until kubelet
-- has created its directories: anything here before its first start would look
-- like the state of another worker to it.
plugins :: Env -> IO [Fd]
plugins env = inKubelet env $ \found root -> do
  let own fd = changeOwner fd found.rootUID found.rootGID
      listening base name = do
        removeIfExists (handlePath base name)
        bracketOnError (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
          bind sock (SockAddrUnix (handlePath base name))
          setSymbolicLinkOwnerAndGroup (handlePath base name) (fromIntegral found.rootUID) (fromIntegral found.rootGID)
          listen sock 16
          release sock
  beneath False True root "plugins_registry" $ \registry -> beneath False True root "plugins" $ \drivers -> do
    csi <- inDirectory own 0o750 drivers "mesh.idr.io" (`listening` "csi.sock")
    -- Kubelet connects to the first through the second.
    registration <- listening registry "mesh.idr.io-reg.sock"
    pure [csi, registration]

-- Whether the primary CNI's published chain has this plugin.
chained :: Env -> IO Bool
chained env = do
  config <- optionalFile (readJson env.settings.cniConfig) :: IO (Maybe Object)
  pure $ case config >>= K.lookup "plugins" of
    Just (Array found) -> any (\case Object p -> K.lookup "type" p == Just (String "idr-pod-mesh-cni"); _ -> False) found
    _ -> False

-- Kubelet mounts Secrets as tmpfs in its own mount namespace.
withMounted :: Env -> Mounted -> (Fd -> IO a) -> IO a
withMounted env m action = do
  checked [m.pod, m.plugin, m.volume]
  unless (m.plugin `elem` ["kubernetes.io~secret", "kubernetes.io~projected"]) (fail "Not a Secret volume")
  found <- locate env
  (pid, verify) <- case found.firstProcess of
    Just (pid, started) -> pure (show pid, startedAt (show pid) >>= \now -> unless (now == show started) (fail "The worker runtime description is stale"))
    Nothing -> do
      pid <- kubeletPid found
      pure (pid, kubeletPid found >>= \now -> unless (now == pid) (fail "Kubelet was restarted"))
  withDirectory ("/proc" </> pid </> "root/var/lib/kubelet") $ \root -> do
    -- The open handle stays with the process that had this number. Only now
    -- is it certain which one that was.
    verify
    beneath False True root (volumeDirectory m.pod m.plugin m.volume) action
  where
    startedAt pid = do
      stat <- readFile ("/proc" </> pid </> "stat")
      -- The second field can hold spaces and parentheses.
      pure (concat (take 1 (drop 19 (words (reverse (takeWhile (/= ')') (reverse stat)))))))
    kubeletPid found = do
      pid <- filter isDigit <$> readChild "systemctl" ["show", "--property=MainPID", "--value", T.unpack found.kubeletUnit]
      when (pid `elem` ["", "0"]) (fail "Kubelet is not running")
      pure pid

-- A digest is enough to tell which version of the Secret arrived.
readMounted :: Env -> Mounted -> Text -> IO (Maybe Text)
readMounted env m path = withMounted env m $ \directory -> do
  let parts = T.splitOn "/" path
  unless (all (\p -> not (T.null p) && p `notElem` [".", ".."]) parts) (fail "Invalid Secret path")
  file <- optionalFile (openBeneath True False directory (T.unpack path))
  mapM (\fd -> (digest <$> contents fd) `finally` closeFd fd) file

-- The node's name with its API certificate and key as one PEM text, or what
-- it still waits for. Enrollment can take many minutes.
identity :: Env -> IO Value
identity env =
  optionalFile (locate env) >>= \case
    Nothing -> waiting "the worker's namespaces"
    Just found ->
      clientCredential env found >>= \case
        Nothing -> waiting "kubelet's first API certificate"
        Just pem -> do
          node <- readJson env.settings.identityFile :: IO Object
          pure (object ["credential" .= Bytes pem, "node" .= K.lookup "nodeName" node])
  where
    waiting what = pure (object ["waiting" .= (what :: Text)])

-- Kubelet keeps certificate and key in one file, which the worker's own links
-- name. They must not lead to a file of the host or of another worker.
clientCredential :: Env -> Runtime -> IO (Maybe B.ByteString)
clientCredential env found = case (env.settings.client, found.clientCertificate) of
  (Just files, _) -> Just . B.intercalate "\n" <$> mapM B.readFile [files.certificate, files.key]
  (Nothing, Just path) ->
    optionalFile (locateFile path)
      >>= mapM
        ( \fd@(Fd n) -> flip finally (closeFd fd) $ do
            status <- getFdStatus fd
            unless (isRegularFile status && toInteger (fileOwner status) == toInteger found.rootUID) (fail "Kubelet's certificate is not a file of this worker")
            bracket (openFd ("/proc/self/fd" </> show n) ReadOnly defaultFileFlags {cloexec = True}) closeFd contents
        )
  (Nothing, Nothing) -> fail "The worker's runtime description names no API certificate"
