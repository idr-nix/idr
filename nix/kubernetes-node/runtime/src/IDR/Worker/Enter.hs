{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Joining the worker's PID namespace requires a fork. Return from the
-- start command only once the daemon is ready, with its host PID for
-- systemd to supervise, including when it runs in the Pods' cgroup.
module IDR.Worker.Enter (enter, finish) where

import Control.Concurrent (threadWaitRead)
import Control.Exception (bracket)
import Control.Monad (forM_, unless, when)
import Data.ByteString.Char8 qualified as B
import Data.List (isInfixOf, isPrefixOf, isSuffixOf)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import IDR.Common.File (Durability (..), optionalFile, privateFile, removeIfExists, write)
import IDR.Common.State (encodeState, readState)
import IDR.Worker.Linux
import IDR.Worker.Namespaces (exposeLocked)
import IDR.Worker.Ownership (prepareOwned)
import IDR.Worker.Runtime
import IDR.Worker.Settings
import Network.Socket qualified as Socket
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getEnv, getEnvironment)
import System.FilePath (takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files (createSymbolicLink, fileExist, setFileMode, setOwnerAndGroup)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.Signals (sigKILL, sigTERM)
import System.Posix.Types (Fd)
import System.Posix.User (getGroups)
import System.Timeout (timeout)

enter :: Settings -> T.Text -> [String] -> IO ()
enter s roleName command = do
  role <- maybe (fail ("unknown role " ++ T.unpack roleName)) pure (Map.lookup roleName (roles s))
  target <- case command of
    p : args | "/" `isPrefixOf` p -> pure (p, args)
    _ -> fail "expected an absolute program after --"
  file <- getEnv "PIDFILE" >>= privateFile
  manager <- getEnv "NOTIFY_SOCKET"
  env <- getEnvironment
  let environment = ("NOTIFY_SOCKET=" ++ path) : [k ++ "=" ++ v | (k, v) <- env, k /= "NOTIFY_SOCKET", k /= "PIDFILE"]
  when (length path > 107) $ fail "the path of the notification socket is too long"
  bracket (Socket.socket Socket.AF_UNIX Socket.Datagram Socket.defaultProtocol) Socket.close $ \sock -> do
    -- Nobody replaces the namespaces until the program runs in them.
    pid <- withLock s $ do
      d <- maybe (fail ("the namespaces of worker " ++ T.unpack (unit s) ++ " are not running")) pure =<< readDescription s
      ids <- (`running` d) <$> readIds s
      l <- maybe (fail "only a userNamespace worker has namespaces to join") pure (live d)
      endPredecessor (record s roleName)
      (executable, args) <- case roleName of
        "kubelet" -> do
          exposeLocked s (snd target)
          caps <- kubeletCaps l
          pure (restrict caps command)
        -- Create mapped layers and remove even private or sticky Pod files.
        "snapshotter" -> pure (restrict ["chown", "dac_override", "fowner"] command)
        -- Containerd passes its restrictions on to runc and the Pods.
        _ -> pure target
      prepareOwned (workerRoot ids) 0 (roleOwned role)
      removeIfExists path
      Socket.withFdSocket sock passCredentials
      Socket.bind sock (Socket.SockAddrUnix path)
      let owner = workerRoot ids
      setOwnerAndGroup path (fromIntegral owner) (fromIntegral owner)
      setFileMode path 0o600
      subreaper
      groups <- filter (/= 0) . map fromIntegral <$> getGroups
      bracket (traverse (delegateCgroup owner (T.unpack roleName)) (roleCgroup role)) (mapM_ closeFd) $ \cgroup ->
        joining l "user" $ \user -> joining l "mnt" $ \mnt -> joining l "ipc" $ \ipc -> joining l "uts" $ \uts -> joining l "pid" $ \pidns ->
          spawnIn (Join (Just user) (Just mnt) (Just ipc) (Just uts) (Just pidns)) (Just groups) cgroup executable args environment $ \child ->
            forM_ cgroup $ \_ -> do
              state <- privateFile (record s roleName)
              began <- startTime child >>= maybe (fail "worker daemon disappeared during startup") pure
              write Atomic (Just 0o600) state (encodeState 1 (Live child began))
    bracket (pidfd pid) closeFd $ \process ->
      Socket.withFdSocket sock $ \fd -> ready (notification fd process pid)
    -- Later notifications, including containerd's STOPPING, go straight
    -- to systemd. Only the main process may send them.
    removeIfExists path
    createSymbolicLink manager path
    write Atomic (Just 0o600) file (B.pack (show pid ++ "\n"))
  where
    path = runtimeDir s </> "notify-" ++ T.unpack roleName
    ready receive =
      receive >>= \case
        Nothing -> fail (T.unpack roleName ++ " exited before reporting readiness")
        Just packet -> unless ("READY=1" `elem` B.lines packet) (ready receive)

-- Kubelet mounts volumes, sets ownership and sets SGID for fsGroup.
-- Reading /proc/1/ns/pid for its OOM check also needs ptrace privilege
-- when the keeper adopted an init that retained its capabilities.
kubeletCaps :: Live -> IO [String]
kubeletCaps l = do
  status <- B.readFile ("/proc/" ++ show (initPid l) ++ "/status")
  [mask] <- pure [v | ["CapPrm:", v] <- map B.words (B.lines status)]
  pure (["chown", "dac_override", "fowner", "fsetid", "sys_admin"] ++ ["sys_ptrace" | B.any (/= '0') mask])

record :: Settings -> T.Text -> FilePath
record s name = runtimeDir s </> "program-" ++ T.unpack name ++ ".json"

-- An interrupted start can leave a daemon in a different cgroup before
-- systemd has learned its PID. ExecStopPost runs even on startup failure.
finish :: Settings -> IO ()
finish s = withLock s (endPredecessor (record s "containerd"))

endPredecessor :: FilePath -> IO ()
endPredecessor path = do
  previous <- readState 1 path
  forM_ previous $ \l -> do
    -- Pin the process before validating its start time. It can exit at
    -- any point, and its PID can be reused during the grace interval.
    let open = catchIOError (Just <$> pidfd (initPid l)) $ \e -> if isDoesNotExistError e then pure Nothing else ioError e
    bracket open (mapM_ closeFd) $ mapM_ $ \fd -> do
      present <- alive l
      when present $ do
        hPutStrLn stderr ("Ending the previous program " ++ show (initPid l))
        let stop signal = signalPidFd signal fd >> timeout 10000000 (threadWaitRead fd)
        stop sigTERM >>= \case
          Just () -> pure ()
          Nothing -> stop sigKILL >>= maybe (fail "The previous worker daemon did not exit") pure
    removeIfExists path

-- The Pods' cgroups need controllers from every cgroup above them, and a
-- cgroup that passes controllers on can hold no process. systemd starts each
-- process of a unit in the unit's own cgroup, so that one cannot be above
-- the Pods. The program, its shims and the Pods therefore share the cgroup
-- of another unit, which the worker's root manages: it may move a process
-- only between cgroups below one that it can write. Returns the cgroup.procs
-- file of the program's subgroup.
delegateCgroup :: Integer -> String -> FilePath -> IO Fd
delegateCgroup owner role top = do
  own <- B.readFile "/proc/self/cgroup"
  let leaf = top </> role
      inside = "/sys/fs/cgroup/" `isPrefixOf` top && not (".." `isInfixOf` top)
      -- Only a unit's own cgroup, never a slice or the launcher's unit.
      dedicated = any (`isSuffixOf` takeFileName top) [".service", ".scope"] && B.pack (drop (length ("/sys/fs/cgroup" :: String)) top) `notElem` map (B.drop 3) (B.lines own)
  unless (inside && dedicated) $ fail ("expected the cgroup of a unit of its own for the worker's Pods, got " ++ top)
  -- systemd removes the cgroup of a unit without processes, also of an active one.
  present <- doesDirectoryExist top
  unless present $ fail ("the cgroup " ++ top ++ " does not exist: its unit must be active and keep a process in a subgroup")
  createDirectoryIfMissing False leaf
  delegated <- maybe [] (lines . B.unpack) <$> optionalFile (B.readFile "/sys/kernel/cgroup/delegate")
  let files = if null delegated then ["cgroup.procs", "cgroup.threads", "cgroup.subtree_control"] else delegated
  forM_ [top, leaf] $ \dir -> do
    chown dir
    forM_ files $ \f -> do
      exists <- fileExist (dir </> f)
      when exists (chown (dir </> f))
  openFd (leaf </> "cgroup.procs") WriteOnly defaultFileFlags {cloexec = True}
  where
    chown p = setOwnerAndGroup p (fromIntegral owner) (fromIntegral owner)
