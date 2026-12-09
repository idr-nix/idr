{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, mapConcurrently_, race, race_)
import Control.Concurrent.STM
import Control.Exception (bracket, finally, mask, onException)
import Control.Monad (forever, unless, void, when)
import Data.Aeson (FromJSON (..), encode, withObject, (.:))
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Error (throwErrnoIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CUInt (..))
import GHC.Conc (threadWaitRead)
import IDR.Common.File qualified as File
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (limitDescriptors)
import IDR.Common.Readiness qualified as Report
import IDR.Common.State (readJson)
import System.Directory (makeAbsolute)
import System.Environment (getArgs, getEnv, getExecutablePath, lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode (ExitSuccess), die)
import System.FilePath (takeDirectory)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files (setFileMode)
import System.Posix.IO (closeFd)
import System.Posix.Process (executeFile)
import System.Posix.Signals (sigKILL, signalProcessGroup)
import System.Process (CreateProcess (..), StdStream (NoStream), createProcess, getPid, proc, waitForProcess)
import System.Timeout (timeout)
import Text.Read (readMaybe)

foreign import ccall safe "idr_readiness_start" startMonitor :: CString -> CString -> CString -> IO CInt

foreign import ccall unsafe "pidfd_open" pidfdOpen :: CInt -> CUInt -> IO CInt

data Check = Check
  { command :: (String, [String]),
    intervalSeconds :: Int,
    timeoutSeconds :: Int,
    successThreshold :: Int,
    failureThreshold :: Int,
    required :: Bool
  }

instance FromJSON Check where
  parseJSON = withObject "health check" $ \o -> do
    argv <- o .: "exec"
    cmd <- case argv of
      p : args | not (null p) -> pure (p, args)
      _ -> fail "A readiness check needs an executable"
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

runCheck :: Check -> IO Bool
runCheck check = do
  let (program, arguments) = command check
      spec = (proc program arguments) {std_in = NoStream, close_fds = True, create_group = True}
  outcome <- trySync $ mask $ \restore -> do
    (_, _, _, child) <- createProcess spec
    group <- getPid child >>= maybe (fail "Missing probe PID") pure
    let open = fromIntegral <$> throwErrnoIfMinus1 "pidfd_open probe" (pidfdOpen (fromIntegral group) 0)
        stop = signalProcessGroup sigKILL group `catchIOError` \e -> unless (isDoesNotExistError e) (ioError e)
    -- Wait for exit without reaping. Even when the command returned normally,
    -- stop helpers it left in its process group before releasing the group
    -- leader's PID. A timeout or cancellation cleans up the same way.
    result <-
      (bracket open closeFd (\fd -> restore (timeout (micros (timeoutSeconds check)) (threadWaitRead fd))) `finally` stop)
        `onException` void (waitForProcess child)
    status <- waitForProcess child
    pure (result == Just () && status == ExitSuccess)
  pure (either (const False) id outcome)

probe :: TVar (Map Text Sample) -> (Text, Check) -> IO ()
probe samples (name, check) = go Unknown 0 0 0
  where
    go previous passed failed expiry = do
      good <- runCheck check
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

monitor :: FilePath -> FilePath -> IO ()
monitor config report = do
  -- Do not pass service-manager sockets or watchdog notifications to probes.
  -- They can use the service's own credentials and environment.
  mapM_ unsetEnv ["NOTIFY_SOCKET", "WATCHDOG_PID", "WATCHDOG_USEC", "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES"]
  limitDescriptors
  threadWaitRead 4
  closeFd 4
  checks <- readJson config
  invocation <- invocationId
  -- Read once: a credential that systemd refreshes is not what this runs.
  definition <- maybe (pure Nothing) Report.rolloutDefinition =<< lookupEnv "CREDENTIALS_DIRECTORY"
  target <- File.privateFile report
  samples <- newTVarIO Map.empty
  let publish = forever $ do
        now <- Report.bootSeconds
        observed <- readTVarIO samples
        let results = Map.mapWithKey (\name _ -> effective now (Map.lookup name observed)) checks
            ready = all (== Passing) (Map.elems (Map.intersection results (Map.filter required checks)))
            report' = Report.Readiness invocation (now + Report.freshSeconds) ready (Map.map label results) definition
        File.write File.Atomic (Just 0o644) target (BL.toStrict (encode report'))
        threadDelay 1000000
  race_ (threadWaitRead 3) (concurrently_ publish (mapConcurrently_ (probe samples) (Map.toList checks)))

launch :: FilePath -> FilePath -> FilePath -> [String] -> IO ()
launch config report program args = do
  void invocationId
  -- systemd can create the workload's other runtime directories with mode
  -- 0700. Only this separate directory, containing public check statuses, has
  -- to be traversable by the mesh agent.
  setFileMode (takeDirectory report) 0o755
  -- Applications may already consume RUNTIME_DIRECTORY as a single path.
  -- The monitoring directory is an implementation detail of the launcher.
  inherited <- lookupEnv "RUNTIME_DIRECTORY"
  for_ inherited $ \paths ->
    case filter (/= T.pack (takeDirectory report)) (T.splitOn ":" (T.pack paths)) of
      [] -> unsetEnv "RUNTIME_DIRECTORY"
      kept -> setEnv "RUNTIME_DIRECTORY" (T.unpack (T.intercalate ":" kept))
  self <- getExecutablePath
  absolute <- makeAbsolute config
  handle <- withCString self $ \exe ->
    withCString absolute $ \settings ->
      withCString report $ \file -> throwErrnoIfMinus1 "start readiness monitor" (startMonitor exe settings file)
  executeFile program True args Nothing `onException` closeFd (fromIntegral handle)

-- This can run as the last ExecStartPost, including for notify services. The
-- actual main program is already running, and its monitor checks this same
-- invocation without waiting for systemd's start job to finish. systemd waits
-- for this command also when the main program exits meanwhile, so the wait
-- ends with a failure then; without a start timeout it would last forever.
waitReady :: FilePath -> IO ()
waitReady file = do
  invocation <- invocationId
  let attempt = do
        ready <- fromMaybe False . fmap Report.ready <$> Report.readReport file invocation
        unless ready (threadDelay 200000 >> attempt)
  lookupEnv "MAINPID" >>= \case
    Nothing -> attempt
    Just value -> do
      pid <- maybe (die ("Invalid MAINPID " ++ value)) pure (readMaybe value)
      let open = fromIntegral <$> throwErrnoIfMinus1 "pidfd_open main process" (pidfdOpen pid 0)
      outcome <- bracket open closeFd (\fd -> race (threadWaitRead fd) attempt)
      either (const (die "The main process exited before the workload became ready.")) pure outcome

main :: IO ()
main =
  getArgs >>= \case
    "launch" : config : report : "--" : program : args -> launch config report program args
    ["monitor", config, report] -> monitor config report
    ["wait", file] -> waitReady file
    _ -> die "usage: idr-mesh-readiness launch CHECKS REPORT -- PROGRAM [ARG...] | wait REPORT"
