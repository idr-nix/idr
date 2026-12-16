{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The worker's namespaces. In userNamespace mode a long-running service
-- creates the user, mount, IPC, UTS and PID namespaces, builds the worker's
-- view of the file system with its init and the host, and watches the init.
-- Kubelet and containerd join them. The namespaces outlive the service while
-- anything but the init runs in them, as containerd's shims outlive the
-- daemon, and a restarted keeper adopts them. Empty ones end with the service.
module IDR.Worker.Namespaces
  ( reserveIds,
    keep,
    hostMode,
    stop,
    expose,
    exposeLocked,
    viewsConfig,
  )
where

import Control.Concurrent (forkIO, threadDelay, threadWaitRead)
import Control.Concurrent.MVar
import Control.Exception (bracket, finally, onException)
import Control.Monad (forM_, unless, void, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (object, (.=))
import Data.Aeson qualified as Aeson
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word64)
import IDR.Common.File (optionalFile, removeIfExists, touch)
import IDR.Worker.Ids qualified as Ids
import IDR.Worker.Linux
import IDR.Worker.Ownership (prepareOwned)
import IDR.Worker.Ranges
import IDR.Worker.Runtime
import IDR.Worker.Settings
import IDR.Worker.Slots
import IDR.Worker.Views qualified as Views
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Network.Socket qualified as Socket
import Network.Socket.ByteString qualified as SB
import Numeric (showHex)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, listDirectory)
import System.Environment (getEnvironment, lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Posix.Files (fileOwner, getSymbolicLinkStatus, setFileMode)
import System.Posix.IO (closeFd)
import System.Posix.Signals
import System.Posix.Types (Fd (..), ProcessID)
import System.Random (randomIO)
import System.Timeout (timeout)

-- The oneshot before all other units of the worker: reserves its IDs and
-- mounts the host tmpfs for its device nodes, which host units fill.
reserveIds :: Settings -> IO ()
reserveIds s = do
  m <- Ids.readMachine (machine s)
  ranges <- Ids.reserve m (unit s) (Ids.Inventory (units s) (paths s))
  createDirectoryIfMissing True (runtimeDir s </> "ns")
  setFileMode (runtimeDir s) 0o755
  setFileMode (runtimeDir s </> "ns") 0o700
  withLock s $ writeIds s (Ids (segmentsOf ranges) (slots s) (isolation s == "userNamespace"))
  createDirectoryIfMissing True (devices s)
  mounted <- isMountPoint (devices s)
  -- Never mount over device nodes that a host unit already placed.
  unless mounted $
    mountFs (Just "tmpfs") (devices s) (Just "tmpfs") (noSuidFlag + noExecFlag) (Just "mode=0755,size=256k,nr_inodes=1024")

pinFrom :: Settings -> FilePath -> String -> IO ()
pinFrom s source kind = do
  let file = pinFile s kind
  unpin file
  bracket (openNamespace source) closeFd $ \ns -> touch file >> pin ns file

-- Host mounts propagate to other mount namespaces, and the kernel refuses that
-- for a pin of a mount namespace. Open that one through the init.
kinds :: [String]
kinds = ["user", "pid", "ipc", "uts", "net"]

-- Host mode: kubelet runs in the host user namespace with the reservation's
-- Pod ranges in its own view of /etc/subuid and the account they belong to.
hostMode :: Settings -> IO ()
hostMode s = do
  ids <- readIds s
  name <- nodeName s
  withLock s $ do
    previous <- readDescription s >>= maybe (pure Nothing) survivor
    forM_ previous $ \(d, l) -> do
      others <- tenants ids d l
      unless (null others) $ fail (busy others)
      destroy l
    unpinAll (unit s)
    forgetMappings s (hostOfLocal ids)
    prepareOwned 0 (hostOfLocal ids) (owned s)
    let pods = provisionalPods s ids
    n <- exposure s ids pods
    mapM_ touch (subordinateFiles s)
    writeSubordinate s ids n
    pinFrom s "/proc/self/ns/net" "net"
    gen <- newGeneration
    publish s ids (Description name gen Nothing n pods (pinFile s "net") "" [])

-- The worker-local root's host ID, also when the worker now runs without a
-- user namespace and takes its files back.
hostOfLocal :: Ids -> Integer
hostOfLocal ids = case segments ids of
  seg : _ -> host seg
  [] -> 0

-- The settings leave maxPods out when a budget can change it. Kubelet's start
-- then sizes the slots for the effective one.
provisionalPods :: Settings -> Ids -> Integer
provisionalPods s ids = fromMaybe (min 110 (configured ids)) (maxPods s)

-- Kubelet records each Pod's ID range in the numbering of its isolation. Pods
-- that ended without a drain leave their records, which mean other IDs after
-- a change of isolation. Kubelet gives a Pod without a record a new range.
-- Until prepareOwned completes that change, the previous root owns the top.
forgetMappings :: Settings -> Integer -> IO ()
forgetMappings s previous = do
  top <- optionalFile (getSymbolicLinkStatus (kubeletRoot s))
  when (fmap (fromIntegral . fileOwner) top == Just previous) $ do
    let pods = kubeletRoot s </> "pods"
    uids <- bracket (openOwned pods) closeFd (listDirectory . opened)
    forM_ uids $ \uid ->
      bracket (openOwned (pods </> uid)) closeFd $ \pod -> removeIfExists (opened pod </> "userns")
    unless (null uids) $
      hPutStrLn stderr ("Removed the recorded ID ranges of " ++ show (length uids) ++ " Pods, which the worker had with its other isolation")
  where
    opened descriptor = "/proc/self/fd/" ++ show descriptor

-- Ends the worker's namespaces with everything in them.
stop :: Settings -> IO ()
stop s = withLock s $ do
  readDescription s >>= maybe (pure Nothing) survivor >>= mapM_ (destroy . snd)
  withdrawDescription s
  unpinAll (unit s)

survivor :: Description -> IO (Maybe (Description, Live))
survivor d = case live d of
  Nothing -> pure Nothing
  Just l -> (\present -> if present then Just (d, l) else Nothing) <$> alive l

-- Processes of a running worker besides its init.
tenants :: Ids -> Description -> Live -> IO [Integer]
tenants ids d l =
  filter (/= fromIntegral (initPid l))
    <$> Ids.occupants [Range (host x) (size x) | x <- segments (running ids d)]

busy :: [Integer] -> String
busy pids = "the worker's layout or isolation changed while processes still run in its namespaces; drain it first: " ++ unwords (map show (take 10 pids))

newGeneration :: IO T.Text
newGeneration = do
  n <- randomIO :: IO Word64
  let hex = showHex n ""
  pure (T.pack (replicate (16 - length hex) '0' ++ hex))

-- The runtime adapter reads which views exist and where their sources are.
viewsConfig :: Settings -> Aeson.Value
viewsConfig s =
  object
    [ "version" .= (1 :: Int),
      "root" .= Views.viewsRoot,
      "views" .= views s
    ]

-- What an adopted init must share with this keeper's settings, besides
-- its map.
layoutKey :: Settings -> T.Text
layoutKey s =
  T.pack . show . (hash :: B.ByteString -> Digest SHA256) . BL.toStrict . Aeson.encode $
    object
      [ "binds" .= [(bindSource b, bindTarget b, bindRecursive b, bindReadOnly b, bindShared b) | b <- binds s],
        "views" .= views s,
        "devices" .= devices s
      ]

keep :: FilePath -> Settings -> IO ()
keep settingsPath s = do
  ids <- readIds s
  unless (userNamespace ids) $ fail "the worker namespaces need userNamespace isolation"
  name <- nodeName s
  subreaper
  let key = layoutKey s
      build = create settingsPath s ids name key
  pid <- withLock s $ do
    previous <- readDescription s >>= maybe (pure Nothing) survivor
    case previous of
      Nothing -> build
      Just (d, l) -> do
        others <- tenants ids d l
        let sameMap = mapped d == segments ids
            adopt = do
              hPutStrLn stderr ("Adopted the running worker init " ++ show (initPid l) ++ if sameMap then "" else ". Its next drained start applies the larger ID reservation.")
              publish s (running ids d) d
              pure (initPid l)
        case Policy.start (layout d == key) sameMap (segments ids `extends` mapped d) (not (null others)) of
          Just True -> adopt
          Just False -> do
            hPutStrLn stderr "The worker layout changed: replacing its empty namespaces"
            destroy l >> build
          Nothing -> fail (busy others)
  outcome <- newEmptyMVar
  forM_ [sigTERM, sigINT] $ \sig -> installHandler sig (Catch (void (tryPutMVar outcome True))) Nothing
  watcher <- pidfd pid
  _ <- forkIO (threadWaitRead watcher >> void (tryPutMVar outcome False))
  notifyReady
  requested <- takeMVar outcome
  withLock s $ do
    described <- readDescription s
    -- Another start may have replaced this init already.
    forM_ described $ \d -> forM_ (live d) $ \l -> when (initPid l == pid) $ do
      present <- alive l
      others <- if present then tenants ids d l else pure []
      if requested && not (null others)
        then hPutStrLn stderr "Processes still run in the worker's namespaces: leaving them to the next start"
        else do
          when present $ destroy l
          withdrawDescription s
          unpinAll (unit s)
  unless requested $ do
    hPutStrLn stderr "The worker init exited"
    exitWith (ExitFailure 1)

-- Kills an init. Its PID namespace dies with it.
destroy :: Live -> IO ()
destroy l = do
  signalProcess sigKILL (initPid l)
  let wait n = do
        still <- alive l
        when (still && n > (0 :: Int)) (threadDelay 100000 >> wait (n - 1))
  wait 300
  still <- alive l
  when still $ fail "the previous worker init does not exit"

create :: FilePath -> Settings -> Ids -> T.Text -> T.Text -> IO ProcessID
create settingsPath s ids name key = do
  withdrawDescription s
  unpinAll (unit s)
  forgetMappings s 0
  prepareOwned (workerRoot ids) 0 (owned s)
  let pods = provisionalPods s ids
  n <- exposure s ids pods
  mapM_ touch (subordinateFiles s)
  writeSubordinate s ids n
  requireSubordinate s
  forM_ (binds s) $ \b -> do
    isDir <- doesDirectoryExist (bindSource b)
    when isDir $ createDirectoryIfMissing True (bindTarget b)
  createDirectoryIfMissing True "/run/idr-worker"
  forM_ (views s) $ \v -> do
    exists <- doesDirectoryExist (viewSource v)
    unless exists $ fail ("missing view source " ++ viewSource v)
  let wanted = mapLines (segments ids)
  (hostEnd, initEnd) <- Socket.socketPair Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
  initFd <- Socket.unsafeFdSocket initEnd
  env <- getEnvironment
  child <-
    bracket
      (newUserNamespace wanted wanted)
      closeFd
      ( \userns ->
          spawnInit userns (hostName name) (Fd initFd) (initProgram s) ["init", settingsPath, show initFd] [k ++ "=" ++ v | (k, v) <- env, k `elem` ["PATH", "LANG", "LOCALE_ARCHIVE", "TZDIR"]]
      )
      `finally` Socket.close initEnd
  flip onException (signalProcess sigKILL child) $ do
    expect hostEnd "ready"
    bracket (openNamespace ("/proc/" ++ show child ++ "/ns/mnt")) closeFd $ \mnt -> do
      attachSysfs mnt
      forM_ (binds s) $ \b -> do
        tree <- (if bindRecursive b then cloneRecursive else cloneTree) (bindSource b)
        flip finally (closeFd tree) $ do
          receiveOnly tree
          when (bindReadOnly b) (setReadOnly tree)
          attachIn mnt 0 [(tree, bindTarget b)]
      Views.prepare s ids mnt 0 n
    forM_ kinds $ \kind -> pinFrom s ("/proc/" ++ show child ++ "/ns/" ++ kind) kind
    gen <- newGeneration
    SB.sendAll hostEnd "go\n"
    expect hostEnd "running"
    started <- maybe (fail "the worker init disappeared") pure =<< startTime child
    publish s ids (Description name gen (Just (Live child started)) n pods (pinFile s "net") key (segments ids))
    SB.sendAll hostEnd "published\n"
    Socket.close hostEnd
  pure child

-- Linux limits a host name to 64 characters. Shortened names stay distinct.
hostName :: T.Text -> String
hostName name
  | T.length name <= 63 = T.unpack name
  | otherwise = T.unpack (T.dropWhileEnd (`elem` ("-." :: String)) (T.take 46 name)) ++ "-" ++ take 16 (show digest)
  where
    digest = hash (encodeUtf8 name) :: Digest SHA256

expect :: Socket.Socket -> B.ByteString -> IO ()
expect sock word = do
  line <- timeout 120000000 (SB.recv sock 64)
  case line of
    Just got | B.strip got == word -> pure ()
    Just got | B.null got -> fail ("the worker init exited before " ++ B.unpack word)
    Just got -> fail ("the worker init reported " ++ B.unpack (B.strip got))
    Nothing -> fail ("the worker init did not report " ++ B.unpack word)

notifyReady :: IO ()
notifyReady =
  lookupEnv "NOTIFY_SOCKET" >>= \case
    Nothing -> pure ()
    Just path -> do
      let destination = case path of
            '@' : rest -> '\NUL' : rest
            _ -> path
      bracket (Socket.socket Socket.AF_UNIX Socket.Datagram Socket.defaultProtocol) Socket.close $ \sock ->
        SB.sendAllTo sock "READY=1" (Socket.SockAddrUnix destination)

-- Before kubelet starts: grow the exposed slots to its effective maxPods,
-- or shrink them when no recorded Pod mapping needs the excess.
expose :: Settings -> [String] -> IO ()
expose s = withLock s . exposeLocked s

exposeLocked :: Settings -> [String] -> IO ()
exposeLocked s args = do
  reserved <- readIds s
  pods <- effectiveMaxPods args
  d <- maybe (fail ("worker " ++ T.unpack (unit s) ++ " is not running")) pure =<< readDescription s
  let ids = running reserved d
  n <- exposure s ids pods
  writeSubordinate s ids n
  forM_ (live d) $ \l -> joining l "mnt" $ \mnt -> do
    when (n > exposed d) $ do
      -- An attempt that failed may have attached some of them.
      Views.withdraw s ids mnt (exposed d) n
      Views.prepare s ids mnt (exposed d) n
    when (n < exposed d) $ Views.withdraw s ids mnt n (exposed d)
    -- Every NixOS activation replaces these files in /etc by rename,
    -- which removes the worker's mounts on them. Kubelet, which reads them
    -- only when it starts, would then find the host's ranges, or none.
    requireSubordinate s
    replaced <- bindIn mnt (subordinateBinds s)
    when (replaced > 0) $ hPutStrLn stderr "The host replaced its account or subordinate ID files: bound the worker's files there again"
  publish s ids d {exposed = n, pods = pods}
