{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, mapConcurrently_, race, race_)
import Control.Concurrent.STM hiding (check)
import Control.Exception (bracket, finally, mask, onException)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Aeson (FromJSON (..), withObject, (.:))
import Data.Int (Int64)
import Data.List (elemIndices)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Error (throwErrnoIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CUInt (..))
import GHC.Conc (threadWaitRead)
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (limitDescriptors)
import IDR.Common.Readiness qualified as Report
import IDR.Common.State (readJson)
import System.Directory (createDirectory, createDirectoryIfMissing, doesFileExist, makeAbsolute, removePathForcibly)
import System.Environment (getArgs, getEnv, getEnvironment, getExecutablePath, lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode (ExitSuccess), die)
import System.FilePath (takeDirectory)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files (setFdMode, setFileMode)
import System.Posix.IO (FdOption (CloseOnExec), OpenFileFlags (..), OpenMode (WriteOnly), closeFd, defaultFileFlags, dup, dupTo, openFd, setFdOption)
import System.Posix.Process (executeFile, getProcessID)
import System.Posix.Signals (sigKILL, signalProcessGroup)
import System.Posix.Types (Fd (..))
import System.Process (CreateProcess (..), StdStream (NoStream), createProcess, getPid, proc, waitForProcess)
import System.Systemd.Daemon (notifyReady)
import System.Timeout (timeout)
import Text.Read (readMaybe)

foreign import ccall safe "idr_readiness_start" startMonitor :: CString -> CString -> CInt -> IO CInt

foreign import ccall unsafe "pidfd_open" pidfdOpen :: CInt -> CUInt -> IO CInt

type Command = (String, [String])

data Settings = Settings (Maybe Command) (Map Text Check)

instance FromJSON Settings where
  parseJSON = withObject "probe settings" $ \o -> do
    startup <- o .: "startupCheck" >>= traverse executable
    Settings startup <$> o .: "checks"

executable :: (MonadFail m) => [String] -> m Command
executable (p : args) | not (null p) = pure (p, args)
executable _ = fail "A readiness check needs an executable"

data Check = Check
  { command :: Command,
    intervalSeconds :: Int,
    timeoutSeconds :: Int,
    successThreshold :: Int,
    failureThreshold :: Int,
    required :: Bool
  }

instance FromJSON Check where
  parseJSON = withObject "health check" $ \o -> do
    cmd <- o .: "exec" >>= executable
    let positive key = do
          n <- o .: key
          unless (n >= 1) (fail "Readiness interval or threshold must be positive")
          pure n
    Check cmd <$> positive "intervalSeconds" <*> positive "timeoutSeconds" <*> positive "successThreshold" <*> positive "failureThreshold" <*> o .: "required"

data Verdict = Unknown | Passing | Failing deriving (Eq)

label :: Verdict -> Text
label Unknown = "unknown"
label Passing = "pass"
label Failing = "fail"

data Sample = Sample {verdict :: Verdict, expires :: Int64}

-- Neither a late sample nor a late reporter may hold a workload ready. A
-- missed deadline also clears its prior run of consecutive successes.
effective :: Int64 -> Maybe Sample -> Verdict
effective now (Just sample) | now < expires sample = verdict sample
effective _ _ = Unknown

micros :: Int -> Int
micros seconds = seconds * 1000000

invocationId :: IO Text
invocationId = do
  value <- T.pack <$> getEnv "INVOCATION_ID"
  let hex c = c >= '0' && c <= '9' || c >= 'a' && c <= 'f'
  unless (T.length value == 32 && T.all hex value) (fail "Invalid systemd invocation ID")
  pure value

type Run = Int -> Command -> IO Bool

runCheck :: [(String, String)] -> Run
runCheck environment seconds (program, arguments) = do
  let spec = (proc program arguments) {env = Just environment, std_in = NoStream, close_fds = True, create_group = True}
  outcome <- trySync $ mask $ \restore -> do
    (_, _, _, child) <- createProcess spec
    group <- getPid child >>= maybe (fail "Missing probe PID") pure
    let open = fromIntegral <$> throwErrnoIfMinus1 "pidfd_open probe" (pidfdOpen (fromIntegral group) 0)
        stop = signalProcessGroup sigKILL group `catchIOError` \e -> unless (isDoesNotExistError e) (ioError e)
    -- Wait for exit without reaping. Even when the command returned normally,
    -- stop helpers it left in its process group before releasing the group
    -- leader's PID. A timeout or cancellation cleans up the same way.
    result <-
      (bracket open closeFd (\fd -> restore (timeout (micros seconds) (threadWaitRead fd))) `finally` stop)
        `onException` void (waitForProcess child)
    status <- waitForProcess child
    pure (result == Just () && status == ExitSuccess)
  pure (either (const False) id outcome)

probe :: Run -> TVar (Map Text Sample) -> (Text, Check) -> IO ()
probe run samples (name, check) = go Unknown 0 0 0
  where
    go previous passed failed expiry = do
      good <- run (timeoutSeconds check) (command check)
      now <- Report.bootSeconds
      let fresh = now < expiry
          successes = if good then min (successThreshold check) (1 + if fresh then passed else 0) else 0
          failures = if good then 0 else min (failureThreshold check) (1 + if fresh then failed else 0)
          next
            | successes >= successThreshold check = Passing
            | failures >= failureThreshold check = Failing
            | fresh = previous
            | otherwise = Unknown
          until' = now + fromIntegral (intervalSeconds check + timeoutSeconds check) + Report.freshSeconds
      atomically (modifyTVar' samples (Map.insert name (Sample next until')))
      when (next /= previous) $ logLine ("Readiness check " ++ T.unpack name ++ " is " ++ T.unpack (label next))
      threadDelay (micros (intervalSeconds check))
      go next successes failures until'

-- The monitor has the report as descriptor 5; see cbits/launch.c.
monitor :: FilePath -> IO ()
monitor config = do
  limitDescriptors
  threadWaitRead 4
  closeFd 4
  setFdOption (Fd 5) CloseOnExec True
  race_ (threadWaitRead 3) (watch (pure True) config (Fd 5))

-- In a network-only workload the probes are the foreground program.
watch :: IO Bool -> FilePath -> Fd -> IO ()
watch networkReady config report = do
  Settings startup checks <- readJson config
  -- The monitor may notify systemd. Its probe children must not inherit
  -- the service manager's sockets or its watchdog.
  let private = ["NOTIFY_SOCKET", "WATCHDOG_PID", "WATCHDOG_USEC", "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES"]
  environment <- filter ((`notElem` private) . fst) <$> getEnvironment
  invocation <- invocationId
  -- Read once: a credential that systemd refreshes is not what this runs.
  definition <- maybe (pure Nothing) Report.rolloutDefinition =<< lookupEnv "CREDENTIALS_DIRECTORY"
  samples <- newTVarIO Map.empty
  let run = runCheck environment
      start check = do
        ok <- run 30 check
        if ok then void notifyReady else threadDelay 1000000 >> start check
      publish = forever $ do
        now <- Report.bootSeconds
        connected <- networkReady
        observed <- readTVarIO samples
        let results = Map.mapWithKey (\name _ -> effective now (Map.lookup name observed)) checks
            ready = connected && all (== Passing) (Map.elems (Map.intersection results (Map.filter required checks)))
            report' = Report.Readiness invocation (now + Report.freshSeconds) ready (Map.map label results) definition
        Report.writeReport report report'
        threadDelay 1000000
  concurrently_ (mapM_ start startup) $
    concurrently_ publish (mapConcurrently_ (probe run samples) (Map.toList checks))

-- The name of the report's descriptor, which OpenFile= gives.
reportName :: Text
reportName = "idr-mesh-readiness"

-- systemd passes the report among the service's descriptors, from 3 on, as
-- sd_listen_fds(3) describes. The application gets its own descriptors as if
-- the report had never been among them.
takeReport :: IO Fd
takeReport = do
  pid <- getProcessID
  owner <- (>>= readMaybe) <$> lookupEnv "LISTEN_PID"
  count <- (>>= readMaybe) <$> lookupEnv "LISTEN_FDS"
  names <- maybe [] (T.splitOn ":" . T.pack) <$> lookupEnv "LISTEN_FDNAMES"
  passed <- case (owner, count) of
    (Just listener, Just n) | listener == pid && n == length names -> pure n
    _ -> fail "systemd passed no readiness report"
  index <- case elemIndices reportName names of
    [i] -> pure i
    _ -> fail "Expected one descriptor named idr-mesh-readiness"
  let at i = Fd (fromIntegral (3 + i))
  report <- dup (at index)
  setFdOption report CloseOnExec True
  forM_ [index + 1 .. passed - 1] $ \i -> dupTo (at i) (at (i - 1))
  closeFd (at (passed - 1))
  case take index names ++ drop (index + 1) names of
    [] -> mapM_ unsetEnv ["LISTEN_PID", "LISTEN_PIDFDID", "LISTEN_FDS", "LISTEN_FDNAMES"]
    kept -> do
      setEnv "LISTEN_FDS" (show (length kept))
      setEnv "LISTEN_FDNAMES" (T.unpack (T.intercalate ":" kept))
  pure report

launch :: FilePath -> FilePath -> [String] -> IO ()
launch config program args = do
  void invocationId
  report <- takeReport
  self <- getExecutablePath
  absolute <- makeAbsolute config
  handle <- withCString self $ \exe ->
    withCString absolute $ \settings ->
      throwErrnoIfMinus1 "start readiness monitor" (startMonitor exe settings (fromIntegral report))
  closeFd report
  executeFile program True args Nothing `onException` closeFd (fromIntegral handle)

-- As root before the main process: an empty report in a directory that only
-- root changes, which systemd opens for the launcher with OpenFile=. The
-- previous start's report goes, as does a directory of the workload's own
-- where a launcher wrote before.
prepare :: FilePath -> IO ()
prepare report = do
  let directory = takeDirectory report
      parent = takeDirectory directory
  createDirectoryIfMissing False parent
  setFileMode parent 0o755
  removePathForcibly directory
  createDirectory directory
  setFileMode directory 0o755
  fd <- openFd report WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True, nofollow = True, cloexec = True}
  setFdMode fd 0o644 `finally` closeFd fd

data Outcome = Ready | Exited

-- This can run as the last ExecStartPost, including for notify services. The
-- actual main program is already running, and its monitor checks this same
-- invocation without waiting for systemd's start job to finish. systemd
-- waits for this command even after the main process exits, whose report
-- then never turns ready: the start fails instead, and Restart= applies.
waitReady :: FilePath -> IO ()
waitReady file = do
  invocation <- invocationId
  mainPid <- maybe (fail "Missing or invalid MAINPID") pure . (>>= readMaybe) =<< lookupEnv "MAINPID"
  let open = fromIntegral <$> throwErrnoIfMinus1 "pidfd_open main process" (pidfdOpen mainPid 0)
      attempt = do
        ready <- fromMaybe False . fmap Report.ready <$> Report.readReport file invocation
        if ready then pure Ready else threadDelay 200000 >> attempt
  outcome <- bracket open closeFd $ \fd -> either id id <$> race (Exited <$ threadWaitRead fd) attempt
  case outcome of
    Ready -> pure ()
    Exited -> die "The main process exited before it was ready"

main :: IO ()
main =
  getArgs >>= \case
    "launch" : config : "--" : program : args -> launch config program args
    ["monitor", config] -> monitor config
    ["watch", config, marker] -> takeReport >>= watch (doesFileExist marker) config
    ["prepare", report] -> prepare report
    ["wait", report] -> waitReady report
    _ -> die "usage: idr-mesh-readiness launch CHECKS -- PROGRAM [ARG...] | watch CHECKS NETWORK_READY | prepare REPORT | wait REPORT"
