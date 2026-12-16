{-# LANGUAGE DeriveAnyClass #-}

-- The cluster's own etcd holds the version with the data it describes.
module Versions (run) where

import Control.Concurrent (threadDelay)
import Control.Exception (finally)
import Control.Monad (unless, when)
import Data.Aeson (FromJSON, ToJSON, eitherDecodeFileStrict, eitherDecodeStrict, encode)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (intercalate)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import MAlonzo.Code.Version (admit, advance)
import Numeric.Natural (Natural)
import System.Environment (getEnv)
import System.Exit (die)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Process (callProcess, readProcess)
import System.Timeout (timeout)
import Text.Printf (printf)

data Version = Version {major, minor :: Natural}
  deriving (Eq, Ord, Generic, FromJSON, ToJSON)

instance Show Version where
  show (Version x y) = show x ++ "." ++ show y

data Config = Config
  { version :: Version,
    oldest :: Maybe Version,
    selected :: Maybe FilePath,
    address :: String,
    existing :: Maybe Version,
    prefix, key, etcdctl :: String,
    arguments :: [String],
    unit, systemctl :: Maybe String
  }
  deriving (Generic, FromJSON)

data Server = Server
  { owner :: String,
    acts :: Version,
    started :: Bool,
    limit :: Maybe Version,
    seen :: Maybe Integer
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

-- A crashed start may already have written data, but cannot count as
-- completing the intermediate step. Remember both bounds through a stop.
data Record = Record
  { format :: Int,
    confirmed, highest :: Version,
    servers :: Map String Server,
    turn :: Maybe String
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

guardVersion :: Version -> [(String, Version)] -> IO ()
guardVersion target entries =
  unless (all ((== major target) . major) bounds && admit (toInteger (minor target)) (map (toInteger . minor) bounds)) $
    die $
      "Refusing Kubernetes API server " ++ show target ++ " (" ++ details ++ "). Change one minor version at a time."
  where
    bounds = map snd entries
    details = intercalate ", " [name ++ " " ++ show v | (name, v) <- entries]

-- A rollback can leave only an older version serving. Keep its version
-- when the last server stops, also across a total outage.
registered :: Record -> Map String Server -> Record
registered r members = r {servers = members, confirmed = active}
  where
    active = case [acts s | s <- Map.elems members, started s] of
      [] -> confirmed r
      vs -> maximum vs

-- A reservation from before heartbeats were introduced never expires.
-- An offline or still starting member holds the next step for one hour.
present :: Integer -> Record -> Record
present now r = (registered r members) {turn = keep}
  where
    members = Map.filter (maybe True (> now - 3600) . seen) (servers r)
    keep = turn r >>= \a -> if Map.member a members then Just a else Nothing

capacity :: Server -> Version
capacity s = fromMaybe (acts s) (limit s)

-- Complete the current step everywhere before beginning another. No new
-- promise is made for a server that has not yet reached readiness.
next :: Version -> [Server] -> Version
next v members
  | all (\s -> started s && acts s == v) members =
      v {minor = fromInteger (advance (toInteger (minor v)) (map (toInteger . minor . capacity) members))}
  | otherwise = v

choose :: Version -> Version -> Version -> Version
choose low high v = max low (min high v)

run :: String -> FilePath -> IO ()
run "check" file = do
  (low, high) <- either die pure (eitherDecodeStrict (BS.pack file))
  before <- BS.getContents >>= either die pure . eitherDecodeStrict
  current <- case selected before of
    Nothing -> pure (version before)
    Just path -> do
      raw <- BS.readFile path
      case BS.split '.' raw of
        [x, y] -> Version <$> parse x <*> parse y
        _ -> die "Invalid running API version."
  guardVersion (choose low high current) [(address before, current)]
  where
    parse = either die pure . eitherDecodeStrict
run action file = do
  cfg <- eitherDecodeFileStrict file >>= either die pure
  case (action, systemctl cfg, unit cfg) of
    ("follow", Just ctl, Just service) -> follow cfg ctl service
    ("follow", _, _) -> die "Missing API server unit."
    _ -> do
      invocation <- getEnv "INVOCATION_ID"
      result <- update cfg action invocation
      case (action, selected cfg, result >>= Map.lookup (address cfg) . servers) of
        ("start", Just path, Just s) -> do
          writeFile path (show (acts s))
          putStrLn ("Starting Kubernetes API at " ++ show (acts s))
        ("start", _, _) -> die "No API server reservation."
        _ -> pure ()

-- Bound to one invocation. A partitioned server must re-register well
-- before peers are allowed to discard its last heartbeat.
follow :: Config -> FilePath -> String -> IO ()
follow cfg ctl service = do
  invocation <- takeWhile (/= '\n') <$> readProcess ctl ["show", "-p", "InvocationID", "--value", service] ""
  when (null invocation) $ die "No running API server."
  let restart = callProcess ctl ["--no-block", "--job-mode=fail", "try-restart", service]
      watch lastSeen = do
        start <- getMonotonicTime
        result <- catchIOError (update cfg "follow" invocation) $ \err -> do
          hPutStrLn stderr (show err)
          pure Nothing
        case result of
          Nothing
            | start - lastSeen >= 1800 -> restart
            | otherwise -> threadDelay 10000000 >> watch lastSeen
          Just r -> case Map.lookup (address cfg) (servers r) of
            Just s
              | owner s == invocation ->
                  if turn r == Just (address cfg)
                    then restart
                    else do
                      let pending = any (\m -> capacity m > acts m) (servers r)
                      threadDelay (if pending then 10000000 else 120000000)
                      watch start
            _ -> restart
  -- Let clients observe a newly served version before the next step.
  threadDelay 10000000
  getMonotonicTime >>= watch

update :: Config -> String -> String -> IO (Maybe Record)
update cfg action invocation = do
  calls <- newIORef (0 :: Int)
  begin <- getMonotonicTime
  let cpuTicks = do
        times <- getProcessTimes
        pure (sum [realToFrac (f times) | f <- [userTime, systemTime, childUserTime, childSystemTime]] :: Double)
  initialCPU <- cpuTicks
  let report = do
        end <- getMonotonicTime
        count <- readIORef calls
        used <- cpuTicks
        ticks <- getSysVar ClockTick
        let cpu = (used - initialCPU) / fromIntegral ticks
        printf
          "api_version_guard phase=%s target=%s address=%s etcd_calls=%d elapsed_seconds=%.3f cpu_seconds=%.3f\n"
          action
          (show (version cfg))
          (address cfg)
          count
          (end - begin)
          cpu
      ctl args input = do
        modifyIORef' calls (+ 1)
        readProcess (etcdctl cfg) (arguments cfg ++ args) input
      readRecord = ctl ["get", key cfg, "--print-value-only"] ""
      loop = do
        raw <- readRecord
        old <- case lines raw of
          [] -> pure Nothing
          [value] -> do
            record <- either die pure (eitherDecodeStrict (BS.pack value))
            unless (format record == 1) $ die "Unknown Kubernetes API version record format."
            pure (Just record)
          _ -> die "Invalid Kubernetes API version record."
        now <- floor <$> getPOSIXTime
        new <- case old of
          Nothing | action == "start" -> do
            -- Do not read even one Secret when looking for existing data.
            keys <- ctl ["get", prefix cfg, "--prefix", "--keys-only", "--limit=1"] ""
            let initial v = reserve now (Record 1 v v Map.empty Nothing)
            case (null keys, existing cfg) of
              (True, _) -> initial (version cfg)
              (_, Just v) -> initial v
              _ -> do
                latest <- readRecord
                when (null latest) $ die "Kubernetes data without a version record. Set etcd.existingVersion to the version that served this data."
                pure Nothing
          Just r -> change now (present now r)
          Nothing -> pure Nothing
        case new of
          Nothing | action == "start" -> loop
          Just r | old /= new -> do
            let compareKey = case lines raw of
                  [] -> "version(" ++ show (key cfg) ++ ") = \"0\""
                  value : _ -> "value(" ++ show (key cfg) ++ ") = " ++ show value
                put = "put " ++ key cfg ++ " " ++ show (BL.unpack (encode r))
            result <- ctl ["txn"] (unlines [compareKey, "", put, "", ""])
            case lines result of
              "SUCCESS" : _ -> pure new
              "FAILURE" : _ -> loop
              _ -> die "No result for Kubernetes API version transaction."
          _ -> pure new
  result <-
    timeout (if action == "stop" then 2000000 else 15000000) loop
      `finally` catchIOError report (const (pure ()))
  case result of
    Nothing -> ioError (userError "Timed out checking Kubernetes API versions in etcd.")
    Just Nothing | action == "ready" -> die "API server started without its reservation in etcd."
    Just r -> pure r
  where
    here = address cfg
    change now r
      | action == "start" = reserve now r
      | Just s <- Map.lookup here (servers r),
        owner s == invocation =
          let store server = registered r (Map.insert here server (servers r))
              fresh = s {seen = Just now}
              wanted = next (confirmed r) (Map.elems (servers r))
              eligible = all started (servers r) && acts s < min (capacity s) wanted
              touched = if seen s > Just (now - 120) then r else store fresh
           in case action of
                "ready" -> pure (Just (store fresh {started = True}))
                "stop" -> pure (Just (store fresh {started = False}))
                "follow"
                  | turn r == Nothing && eligible -> pure (Just (store fresh) {turn = Just here})
                  | otherwise -> pure (Just touched)
                _ -> die "Unknown version action."
      | action == "ready" = die "Lost API server reservation."
      | otherwise = pure (Just r)
    reserve now r = do
      let others = Map.delete here (servers r)
          current = confirmed r
          caughtUp = maybe True ((>= current) . acts) (Map.lookup here (servers r))
          wanted = if Map.null others || (turn r == Just here && caughtUp) then next current (Map.elems others) else current
          target = choose (fromMaybe (version cfg) (oldest cfg)) (version cfg) wanted
          entry = Server invocation target False (Just (version cfg)) (Just now)
          held = if turn r == Just here then Nothing else turn r
      guardVersion target (("served", current) : ("attempted", highest r) : Map.toList (Map.map acts others))
      pure (Just r {highest = max target (highest r), servers = Map.insert here entry others, turn = held})
