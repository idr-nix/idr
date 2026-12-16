-- Kernel interfaces for namespaces and mounts. Operations that must run in
-- a single-threaded process fork in C, see cbits/worker.c.
module IDR.Worker.Linux
  ( newUserNamespace,
    pin,
    unmount,
    cloneTree,
    idmapTree,
    receiveOnly,
    setReadOnly,
    attachIn,
    detachIn,
    bindIn,
    attachSysfs,
    Join (..),
    spawnIn,
    spawnInit,
    restrict,
    openOwned,
    shiftBelow,
    emptyBelow,
    subreaper,
    pidfd,
    signalPidFd,
    passCredentials,
    notification,
    mountFs,
    cloneRecursive,
    openNamespace,
    bindFlag,
    readOnlyFlag,
    noSuidFlag,
    noDevFlag,
    noExecFlag,
    moveFlag,
    sharedFlag,
    report,
  )
where

import Control.Exception (bracket)
import Control.Monad (void, when)
import Data.ByteString qualified as BS
import Foreign hiding (void)
import Foreign.C
import System.IO.Error (catchIOError)
import System.Posix.Files (deviceID, fileID, getFileStatus)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, fdWriteBuf, openFd)
import System.Posix.Signals (Signal)
import System.Posix.Types (CGid (..), CPid (..), CSsize (..), Fd (..), ProcessID)

-- Entering the user namespace restores a full capability set. Drop setup
-- privileges and lock out namespace and identity changes before exec.
restrict :: [String] -> [String] -> (FilePath, [String])
restrict caps command =
  let bound = "--bounding-set=-all" ++ concatMap (",+" ++) caps
   in ("@setpriv@", ["--no-new-privs", "--seccomp-filter=@filter@", bound, "--"] ++ command)

foreign import ccall safe "idr_new_userns" c_new_userns :: CString -> CString -> IO CInt

foreign import ccall safe "idr_pin" c_pin :: CInt -> CString -> IO CInt

foreign import ccall safe "idr_unmount" c_unmount :: CString -> CInt -> IO CInt

foreign import ccall unsafe "idr_clone_tree" c_clone_tree :: CString -> IO CInt

foreign import ccall unsafe "idr_idmap_tree" c_idmap_tree :: CInt -> CInt -> CInt -> IO CInt

foreign import ccall safe "idr_attach_in" c_attach_in :: CInt -> Word32 -> CInt -> Ptr CInt -> Ptr CString -> Ptr CInt -> IO CInt

foreign import ccall safe "idr_detach_in" c_detach_in :: CInt -> Word32 -> CInt -> Ptr CString -> IO CInt

foreign import ccall safe "idr_bind_in" c_bind_in :: CInt -> CInt -> Ptr CInt -> Ptr Word64 -> Ptr Word64 -> Ptr CString -> Ptr CInt -> IO CInt

foreign import ccall unsafe "idr_open_owned" c_open_owned :: CString -> IO CInt

foreign import ccall safe "idr_shift_below" c_shift_below :: CInt -> Word32 -> Word32 -> IO CInt

foreign import ccall safe "idr_empty_below" c_empty_below :: CInt -> IO CInt

foreign import ccall safe "idr_attach_sysfs" c_attach_sysfs :: CInt -> Ptr CInt -> IO CInt

foreign import ccall safe "idr_spawn_in" c_spawn_in :: Ptr CInt -> Ptr CGid -> CInt -> CInt -> CInt -> CInt -> CInt -> CString -> Ptr CString -> Ptr CString -> IO CPid

foreign import ccall safe "idr_spawn_init" c_spawn_init :: CInt -> CString -> CInt -> CInt -> CString -> Ptr CString -> Ptr CString -> IO CPid

foreign import ccall unsafe "idr_subreaper" c_subreaper :: IO CInt

foreign import ccall unsafe "idr_pidfd" c_pidfd :: CPid -> IO CInt

foreign import ccall unsafe "idr_signal_pidfd" c_signal_pidfd :: CInt -> CInt -> IO CInt

foreign import ccall unsafe "idr_passcred" c_passcred :: CInt -> IO CInt

foreign import ccall safe "idr_notification" c_notification :: CInt -> CInt -> CPid -> CString -> CSize -> IO CSsize

foreign import ccall unsafe "idr_mount" c_mount :: CString -> CString -> CString -> CULong -> CString -> IO CInt

foreign import ccall unsafe "idr_receive_only" c_receive_only :: CInt -> IO CInt

foreign import ccall unsafe "idr_readonly_tree" c_readonly_tree :: CInt -> IO CInt

foreign import ccall unsafe "idr_clone_recursive" c_clone_recursive :: CString -> IO CInt

check :: String -> IO CInt -> IO CInt
check what = throwErrnoIfMinus1 what

check_ :: String -> IO CInt -> IO ()
check_ what = void . check what

fd :: CInt -> Fd
fd = Fd

raw :: Fd -> CInt
raw (Fd n) = n

-- uid_map and gid_map lines, each "inside host count".
newUserNamespace :: String -> String -> IO Fd
newUserNamespace uids gids =
  withCString uids $ \u -> withCString gids $ \g ->
    fd <$> check "create user namespace" (c_new_userns u g)

pin :: Fd -> FilePath -> IO ()
pin descriptor target = withCString target $ \t -> check_ ("pin namespace at " ++ target) (c_pin (raw descriptor) t)

unmount :: Bool -> FilePath -> IO ()
unmount detach target = withCString target $ \t ->
  check_ ("unmount " ++ target) (c_unmount t (if detach then 1 else 0))

cloneTree :: FilePath -> IO Fd
cloneTree path = withCString path $ \p -> fd <$> check ("clone mount " ++ path) (c_clone_tree p)

idmapTree :: FilePath -> Fd -> Fd -> Bool -> IO ()
idmapTree path tree userns readOnly =
  check_ ("apply an ID mapping to " ++ path ++ "; its file system must support ID-mapped mounts") (c_idmap_tree (raw tree) (raw userns) (if readOnly then 1 else 0))

-- A copied mount receives mount events from its origin but sends none.
receiveOnly :: Fd -> IO ()
receiveOnly tree = check_ "make mount receive only" (c_receive_only (raw tree))

setReadOnly :: Fd -> IO ()
setReadOnly tree = check_ "make mount read-only" (c_readonly_tree (raw tree))

cloneRecursive :: FilePath -> IO Fd
cloneRecursive path = withCString path $ \p -> fd <$> check ("clone mounts at " ++ path) (c_clone_recursive p)

-- The owner is the host ID that creates and reaches the targets.
attachIn :: Fd -> Integer -> [(Fd, FilePath)] -> IO ()
attachIn _ _ [] = pure ()
attachIn mntns owner pairs =
  withArray (map (raw . fst) pairs) $ \trees ->
    withMany withCString (map snd pairs) $ \targets ->
      withArray targets $ \targetArray ->
        alloca $ \failed -> do
          result <- c_attach_in (raw mntns) (fromIntegral owner) (fromIntegral (length pairs)) trees targetArray failed
          when (result < 0) $ do
            index <- peek failed
            let what = if index >= 0 && fromIntegral index < length pairs then snd (pairs !! fromIntegral index) else "the worker mount namespace"
            throwErrno ("attach " ++ what)

detachIn :: Fd -> Integer -> [FilePath] -> IO ()
detachIn _ _ [] = pure ()
detachIn mntns owner targets =
  withMany withCString targets $ \cs -> withArray cs $ \array ->
    check_ "detach worker mounts" (c_detach_in (raw mntns) (fromIntegral owner) (fromIntegral (length targets)) array)

-- Binds each host source over its target in the worker, unless the target
-- is that file already. Returns how many it had to bind.
bindIn :: Fd -> [(FilePath, FilePath)] -> IO Int
bindIn mntns pairs =
  bracket (mapM cloneTree sources) (mapM_ closeFd) $ \trees -> do
    statuses <- mapM getFileStatus sources
    withArray (map raw trees) $ \treeArray ->
      withArray [fromIntegral (deviceID st) | st <- statuses] $ \devices ->
        withArray [fromIntegral (fileID st) | st <- statuses] $ \inodes ->
          withMany withCString (map snd pairs) $ \targets -> withArray targets $ \targetArray ->
            alloca $ \failed -> do
              result <- c_bind_in (raw mntns) (fromIntegral (length pairs)) treeArray devices inodes targetArray failed
              when (result < 0) $ do
                index <- peek failed
                throwErrno ("bind over " ++ if index >= 0 && fromIntegral index < length pairs then snd (pairs !! fromIntegral index) else "files in the worker mount namespace")
              pure (fromIntegral result)
  where
    sources = map fst pairs

openOwned :: FilePath -> IO Fd
openOwned path = withCString path $ \p -> fd <$> check ("open directory " ++ path) (c_open_owned p)

-- Moves 65,536 owner IDs of everything below a directory.
shiftBelow :: Fd -> FilePath -> Integer -> Integer -> IO ()
shiftBelow directory path from to =
  check_ ("change the owners below " ++ path) (c_shift_below (raw directory) (fromIntegral from) (fromIntegral to))

-- Removes everything below a directory on its own mount, but lost+found.
emptyBelow :: Fd -> FilePath -> IO ()
emptyBelow directory path = check_ ("empty " ++ path ++ ", where nothing may be mounted") (c_empty_below (raw directory))

attachSysfs :: Fd -> IO ()
attachSysfs mntns = alloca $ \failed -> do
  result <- c_attach_sysfs (raw mntns) failed
  when (result < 0) $ do
    step <- peek failed
    throwErrno ("attach the worker's /sys (step " ++ show step ++ ")")

data Join = Join {joinUser, joinMount, joinIpc, joinUts, joinPid :: Maybe Fd}

-- Returns the reporting pipe's result: the program's PID.
-- With a cgroup.procs file open for writing, the program starts in that
-- cgroup instead of the caller's.
spawnIn :: Join -> Maybe [Word32] -> Maybe Fd -> FilePath -> [String] -> [String] -> (ProcessID -> IO ()) -> IO ProcessID
spawnIn ns groups cgroup path argv envp record =
  withArray (map (maybe (-1) raw) [joinUser ns, joinMount ns, joinIpc ns, joinUts ns, joinPid ns]) $ \joins ->
    withArray (map CGid (maybe [] id groups)) $ \gids ->
      withProgram path argv envp $ \cpath cargv cenv ->
        bracket pipe (\(r, w) -> closeFd r >> closeFd w) $ \(proceed, release) -> do
          pid <- report $ \w -> c_spawn_in joins gids (maybe (-1) (fromIntegral . length) groups) (maybe (-1) raw cgroup) w (raw proceed) (raw release) cpath cargv cenv
          record pid
          withCString "1" $ \p -> void (fdWriteBuf release (castPtr p) 1)
          pure pid

spawnInit :: Fd -> String -> Fd -> FilePath -> [String] -> [String] -> IO ProcessID
spawnInit userns hostname keep path argv envp =
  withCString hostname $ \h ->
    withProgram path argv envp $ \cpath cargv cenv ->
      report $ \w -> c_spawn_init (raw userns) h w (raw keep) cpath cargv cenv

-- Passes a program's path, its arguments with the path first, and its
-- environment.
withProgram :: FilePath -> [String] -> [String] -> (CString -> Ptr CString -> Ptr CString -> IO a) -> IO a
withProgram path argv envp action =
  withMany withCString (path : argv) $ \args -> withArray0 nullPtr args $ \argArray ->
    withMany withCString envp $ \env -> withArray0 nullPtr env $ \envArray ->
      withCString path $ \cpath -> action cpath argArray envArray

-- Runs a forking C helper that reports {0, pid} or {step, errno} on a pipe.
report :: (CInt -> IO CPid) -> IO ProcessID
report spawn = do
  (r, w) <- pipe
  child <- spawn (raw w) `onFailure` (closeFd r >> closeFd w)
  closeFd w
  when (child < 0) $ closeFd r >> throwErrno "fork"
  code <- bracket (pure r) closeFd $ \reader -> allocaArray 2 $ \buffer -> do
    n <- readAll reader (castPtr buffer) 8
    if n < 8 then pure Nothing else Just <$> peekArray 2 (buffer :: Ptr CInt)
  _ <- reapChild child
  case code of
    Just [0, pid] -> pure (fromIntegral pid)
    Just [step, errno] -> ioError (errnoToIOError ("namespace setup step " ++ show step) (Errno errno) Nothing Nothing)
    _ -> ioError (userError "namespace setup child failed without a report")
  where
    onFailure action cleanup = action `catchIOError` (\e -> cleanup >> ioError e)

foreign import ccall unsafe "pipe2" c_pipe2 :: Ptr CInt -> CInt -> IO CInt

foreign import ccall unsafe "read" c_read :: CInt -> Ptr Word8 -> CSize -> IO CSsize

foreign import ccall safe "waitpid" c_waitpid :: CPid -> Ptr CInt -> CInt -> IO CPid

pipe :: IO (Fd, Fd)
pipe = allocaArray 2 $ \fds -> do
  check_ "pipe" (c_pipe2 fds 0o2000000)
  [a, b] <- peekArray 2 fds
  pure (fd a, fd b)

readAll :: Fd -> Ptr Word8 -> Int -> IO Int
readAll descriptor buffer want = go 0
  where
    go got
      | got >= want = pure got
      | otherwise = do
          n <- c_read (raw descriptor) (buffer `plusPtr` got) (fromIntegral (want - got))
          if n < 0
            then do
              errno <- getErrno
              if errno == eINTR then go got else throwErrno "read"
            else if n == 0 then pure got else go (got + fromIntegral n)

reapChild :: CPid -> IO ()
reapChild child = alloca $ \status -> do
  let loop = do
        r <- c_waitpid child status 0
        when (r < 0) $ do
          errno <- getErrno
          when (errno == eINTR) loop
  loop

pidfd :: ProcessID -> IO Fd
pidfd pid = fd <$> check ("watch process " ++ show pid) (c_pidfd pid)

signalPidFd :: Signal -> Fd -> IO ()
signalPidFd sig handle = check_ "signal worker process" (c_signal_pidfd (raw handle) sig)

passCredentials :: CInt -> IO ()
passCredentials sock = check_ "enable notification credentials" (c_passcred sock)

-- Nothing once the process has exited.
notification :: CInt -> Fd -> ProcessID -> IO (Maybe BS.ByteString)
notification sock process pid = allocaBytes 4096 $ \buf -> do
  n <- throwErrnoIfMinus1 "receive worker notification" (c_notification sock (raw process) pid buf 4096)
  if n == 0 then pure Nothing else Just <$> BS.packCStringLen (buf, fromIntegral n)

subreaper :: IO ()
subreaper = check_ "become child subreaper" c_subreaper

mountFs :: Maybe String -> FilePath -> Maybe String -> CULong -> Maybe String -> IO ()
mountFs source target kind flags options =
  maybeWith withCString source $ \s ->
    withCString target $ \t ->
      maybeWith withCString kind $ \k ->
        maybeWith withCString options $ \o ->
          check_ ("mount " ++ target) (c_mount s t k flags o)

openNamespace :: FilePath -> IO Fd
openNamespace path = openFd path ReadOnly defaultFileFlags {cloexec = True, nofollow = False}

bindFlag, readOnlyFlag, noSuidFlag, noDevFlag, noExecFlag, moveFlag, sharedFlag :: CULong
bindFlag = 4096
readOnlyFlag = 1
noSuidFlag = 2
noDevFlag = 4
noExecFlag = 8
moveFlag = 8192
sharedFlag = 1048576
