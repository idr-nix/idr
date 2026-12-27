{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Systemd owns every restart. A switch can stop observing an existing
-- job without cancelling either shutdown or the ensuing start.
module IDR.Mesh.Rolling.Deploy (start, retry, superseded) where

import Control.Concurrent (newQSem, signalQSem, threadDelay, waitQSem)
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (bracket, bracket_)
import Control.Monad (unless, void, when)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Word (Word32)
import Foreign.C.Error (eSRCH, getErrno, throwErrno)
import Foreign.C.Types (CInt (..), CUInt (..))
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (threadWaitRead)
import IDR.Common.Readiness (reportPath, rolloutDefinition)
import IDR.Mesh.Common
import IDR.Mesh.UnitState
import System.Directory (doesFileExist)
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath ((</>))
import System.Posix.IO (closeFd)
import System.Posix.Types (Fd (..))
import System.Process (callProcess)
import System.Timeout (timeout)
import UnliftIO.Async (pooledForConcurrentlyN)

foreign import ccall unsafe "pidfd_open" pidfdOpen :: CInt -> CUInt -> IO CInt

directory, manifest, pending :: FilePath
directory = "/run/idr-mesh-roll"
manifest = "/etc/idr-mesh/deferred.json"
pending = directory </> "pending.json"

type Targets = Map String (Text, Integer)

-- An existing job is ours only if both the job ID and the old invocation
-- match. Manual stops and restarts can also be in progress during a switch.
type Owner = (Word32, Text)

type Pending = Map String (Text, Maybe Owner)

data Mode = Switch | Retry deriving (Eq)

data Watch = Watch {wanted :: Text, allowance :: Integer, job :: Word32, previous :: Maybe Text}

data Action = Current | Background (Maybe Owner) | Follow Watch | Failed String

running :: String -> IO (Maybe Text)
running name = rolloutDefinition ("/run/credentials" </> name ++ ".service")

requests :: IO Pending
requests = fromMaybe Map.empty <$> readState 1 pending

-- Only the drain hook can cancel safely, while the stop is still waiting
-- behind it. A rollback after SIGTERM must let systemd start the service.
superseded :: String -> Int -> Text -> IO Bool
superseded name jobId old = do
  staged <- requests
  case Map.lookup name staged of
    Just (g, Just owner) | owner == (fromIntegral jobId, old) -> (== Just g) <$> running name
    _ -> pure False

-- The switch stages definitions after daemon-reload. A retry while /etc
-- changes may only apply a definition the switch has already staged.
submit :: Mode -> Set String -> IO (Map String Action)
submit mode background = withFileLock (directory </> "submit.lock") Exclusive $ \_ -> do
  settings <- fromMaybe Map.empty <$> optionalFile (readJson manifest) :: IO Targets
  staged <- requests
  let targets = case mode of
        Switch -> settings
        Retry -> Map.filterWithKey (\name (g, _) -> (fst <$> Map.lookup name staged) == Just g) settings
  before <- unitStates (Map.keys targets)
  definitions <- Map.traverseWithKey (\name _ -> running name) targets
  after <- unitStates (Map.keys targets)
  let attempt (name, (g, seconds)) = do
        let oldJob = Map.lookup name staged >>= snd
            wait = if mode == Switch && Set.notMember name background then seconds else 0
            current = Map.lookup name definitions >>= id
        result <- trySync (decide mode name (g, wait) current oldJob (Map.lookup name before, Map.lookup name after))
        action <- case result of
          Right a -> pure a
          Left e -> do
            let why = name ++ ": " ++ describe e
            logLine why
            pure (if wait > 0 then Failed why else Background Nothing)
        pure (name, action)
  results <- Map.fromList <$> pooledForConcurrentlyN 8 (Map.toList targets) attempt
  let keep name action = do
        (g, _) <- Map.lookup name targets
        case action of
          Current -> Nothing
          Follow w -> Just (g, (job w,) <$> previous w)
          Background owner -> Just (g, owner)
          Failed _ -> Just (g, Nothing)
      outstanding = Map.mapMaybeWithKey keep results
      timer action = callProcess "systemctl" ["--no-block", action, "idr-mesh-roll-retry.timer"]
  unless (Map.null settings) $
    if Map.null outstanding
      then unless (Map.null staged && mode == Switch) $ do
        timer "stop"
        removeIfExists pending
      else do
        when (outstanding /= staged) (atomicWritePrivate pending (encodeState 1 outstanding))
        when (mode == Switch) (timer "start")
  pure results

decide :: Mode -> String -> (Text, Integer) -> Maybe Text -> Maybe Owner -> (Maybe UnitState, Maybe UnitState) -> IO Action
decide mode name (g, seconds) current owner = \case
  -- A start can wait forever for what only the wanted definition has. The
  -- mesh sends the unit no work yet, so replacing it needs no turn. One from
  -- before the unit adopted rolling restarts has no credential. Nor has a unit
  -- that waits for its next automatic restart, but no job either.
  (Just b, Just a)
    | maybe (mode == Switch && unitJobType b == "start") (/= g) current,
      starting b && outdated a,
      Just old <- unitInvocation b,
      unitInvocation a == Just old ->
        replace outdated old
  -- Do not start explicitly stopped units. A first start requested by
  -- a target still needs local startup, even before its job is runnable.
  (_, Just u) | unitJobType u == "start" && unitJob u /= 0 -> pure (follow (unitJob u) Nothing)
  (_, Just u) | unitIdle u -> pure Current
  (Just b, Just a)
    | unitJob a /= 0 || unitActive a == "deactivating" -> pure (Background owner)
    | steady b && steady a,
      Just old <- unitInvocation b,
      unitInvocation a == Just old ->
        if current == Just g
          then pure Current
          else do
            -- A unit first adopting rolling restarts has no credential
            -- yet. Never keep restarting an unreadable replacement.
            case (mode, current) of
              (Retry, Nothing) -> logLine (name ++ ": cannot read the running generation") >> pure Current
              _ -> do
                when (isJust current) (ensureArmed name)
                replace steady old
  _ -> do
    seen <- doesFileExist (reportPath name)
    if seen then fail ("Cannot confirm the state of " ++ name) else pure Current
  where
    steady u = unitActive u == "active" && unitJob u == 0
    starting u = unitActive u == "activating" && unitJobType u `elem` ["", "start"]
    -- A retry would leave a start without a credential that finishes meanwhile.
    outdated u = starting u || (isNothing current && steady u)
    replace expected old = do
      again <- unitState name
      case again of
        Just u | expected u && unitInvocation u == Just old -> do
          queued <- tryRestart name
          logLine (name ++ ": queued restart job " ++ show queued)
          pure (follow queued (Just old))
        _ -> pure (Background owner)
    follow ident old
      | seconds > 0 = Follow (Watch g seconds ident old)
      | otherwise = Background ((ident,) <$> old)
    ensureArmed unit = do
      let companion = "idr-mesh-drain@" ++ unit
      armed <- unitState companion
      unless (any unitRunning armed) $
        callProcess "systemctl" ["--job-mode=fail", "start", companion ++ ".service"]

retry :: IO ()
retry = void (submit Retry Set.empty)

start :: (String -> Int -> IO Bool) -> Set String -> IO (Set String)
start waiting skipped = do
  results <- submit Switch skipped
  let failed = [why | Failed why <- Map.elems results]
  unless (null failed) (fail (unlines failed))
  -- Batch the systemd observations of all simultaneous restarts. A long
  -- shutdown must not prevent us observing another member's deadline.
  limit <- newQSem 8
  let timing name old = bracket_ (waitQSem limit) (signalQSem limit) (stopTiming name old)
      watch query name w = do
        let background why = Just name <$ logLine (name ++ why)
            loop = do
              u <- query name >>= maybe (fail ("Cannot observe " ++ name)) pure
              let next = threadDelay 100000 >> loop
              if unitJob u == job w
                then case previous w of
                  Just old | unitInvocation u == Just old && unitActive u == "active" -> do
                    blocked <- waiting name (fromIntegral (job w))
                    if blocked then background ": waiting for admission in the background" else next
                  Just old
                    | unitInvocation u == Just old && unitSub u `elem` ["stop", "stop-sigterm"] ->
                        timing name old >>= \case
                          Just (pid, since) | pid /= 0 && since /= 0 -> do
                            expired <- stillDraining pid (toInteger since + allowance w * 1000000)
                            if expired then background ": shutdown continues in the background" else next
                          _ -> next
                  _ -> next
                else do
                  unless (unitRunning u && unitInvocation u /= previous w) $
                    fail (name ++ ": restart job " ++ show (job w) ++ " failed or was cancelled")
                  actual <- running name
                  unless (actual == Just (wanted w)) (fail (name ++ " started with a different definition"))
                  pure Nothing
        loop
      observe query (name, action) = case action of
        Background _ -> pure (Just name)
        Follow w -> watch query name w
        _ -> pure Nothing
  withUnitQueries $ \query -> Set.fromList . catMaybes <$> mapConcurrently (observe query) (Map.toList results)

-- systemd records the transition out of active in monotonic microseconds.
-- Watch the old process itself so delayed cleanup and slow startup never
-- consume the drain allowance.
stillDraining :: Word32 -> Integer -> IO Bool
stillDraining pid deadline = bracket open (mapM_ closeFd) (maybe (pure False) wait)
  where
    open = do
      fd <- pidfdOpen (fromIntegral pid) 0
      if fd >= 0
        then pure (Just (Fd fd))
        else do
          errno <- getErrno
          if errno == eSRCH then pure Nothing else throwErrno "pidfd_open"
    wait fd = do
      now <- (`div` 1000) . toInteger <$> getMonotonicTimeNSec
      let left = deadline - now
      if left <= 0
        then pure True
        else do
          elapsed <- isNothing <$> timeout (fromInteger (min left 1000000000)) (threadWaitRead fd)
          if elapsed then wait fd else pure False
