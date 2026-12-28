{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The companion is ordered after the main unit: while its stop command runs,
-- the main unit's stop/restart job is still waiting in systemd's queue. A
-- failed ExecStop alone would let that job proceed. ExecStopPost cancels its
-- exact numeric job unless both admission and the final ownership check pass.
module IDR.Mesh.Rolling (commands) where

import Control.Concurrent (threadDelay)
import Control.Exception (finally)
import Control.Monad (forM_, mfilter, unless, void, when)
import Data.Aeson hiding (Result)
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Common.Readiness (rolloutDefinition)
import IDR.Mesh.Common
import IDR.Mesh.Identity (lowerHex)
import IDR.Mesh.Instance qualified as Instance
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Rolling.Deploy qualified as Deploy
import IDR.Mesh.Rolling.Turn qualified as Turn
import IDR.Mesh.Rolling.Verify qualified as Verify
import Options.Applicative hiding (action)
import System.Directory (doesFileExist)
import System.Environment (getEnv, lookupEnv)
import System.Exit
import System.FilePath ((</>))
import System.Posix.Files (getSymbolicLinkStatus)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)
import Text.Read (readMaybe)

commands :: Parser (IO ())
commands =
  subparser . mconcat $
    [ entry "acquire" "Take a service turn for an operation" (maintain Turn.Acquire <$> unit <*> op),
      entry "confirm" "Confirm ownership immediately before acting" (maintain Turn.Confirm <$> unit <*> op),
      entry "release" "Release a service turn owned by an operation" (maintain Turn.Release <$> unit <*> op),
      entry "serve" "Answer an accepted host turn socket" (Turn.serve <$> strArgument (metavar "CLUSTERS")),
      entry "plan" "Select healthy services before deployment" (Verify.plan <$> strArgument (metavar "SERVICES")),
      entry "verify" "Apply rolling updates and verify healthy services" ((\seconds -> Verify.verify seconds (Deploy.start waiting)) <$> argument auto (metavar "SECONDS")),
      entry "retry" "Retry pending mesh updates" (pure Deploy.retry),
      run "arm" "Arm a workload's restart companion" arm,
      run "drain" "Wait for this unit's maintenance turn and its routing grace" drain,
      run "guard" "Allow the queued job or explicitly cancel it" guardJob,
      run "finish" "Release a completed or canceled operation" finish,
      run "verdict" "Report a canceled configuration change to activation" verdict
    ]
  where
    entry name purpose p = command name (info (p <**> helper) (progDesc purpose))
    unit = argument (eitherReader NS.parseService) (metavar "WORKLOAD")
    op = argument (eitherReader (\s -> if Turn.validOperation (T.pack s) then Right (T.pack s) else Left "Invalid operation ID")) (metavar "OPERATION")
    run name purpose f = entry name purpose (f <$> unit)

maintain :: Turn.Action -> NS.Workload -> Text -> IO ()
maintain action ns op = do
  reply <- Turn.call (Turn.Request action ns op "" Nothing)
  case reply of
    Turn.Granted _ -> pure ()
    Turn.Waiting why _ -> logLine why >> exitWith (ExitFailure 75)
    Turn.Failed why -> fail why

data Settings = Settings
  { generation :: Text,
    drainSeconds :: Int,
    admissionTimeout :: Int,
    restartCheck :: [String],
    synchronous :: Bool
  }

instance FromJSON Settings where
  parseJSON = withObject "rollout settings" $ \o ->
    Settings <$> o .: "generation" <*> o .: "drainSeconds" <*> o .: "admissionTimeoutSeconds" <*> o .:? "restartCheck" .!= [] <*> o .: "waitForRollout"

profilePath :: NS.Workload -> FilePath
profilePath ns = "/etc/idr-mesh/rolling" </> NS.serviceName ns ++ ".json"

profile :: NS.Workload -> IO Settings
profile = readJson . profilePath

-- A switch can remove the profile while the old invocation still has
-- its drain companion. A broken or unreadable link must not grant a restart.
profileRemoved :: NS.Workload -> IO Bool
profileRemoved ns =
  trySync (optionalFile (getSymbolicLinkStatus (profilePath ns))) >>= \case
    Right Nothing -> pure True
    _ -> pure False

file :: NS.Workload -> String -> FilePath
file ns name = "/run/idr-mesh-roll" </> NS.serviceName ns </> name

unitName :: NS.Workload -> String
unitName ns = NS.serviceName ns ++ ".service"

-- What the running invocation started with, which systemd keeps for it.
runningDefinition :: NS.Workload -> IO (Maybe Text)
runningDefinition ns = rolloutDefinition ("/run/credentials" </> unitName ns)

data Job = Job {number :: Int, kind :: Text} deriving (Eq, Show)

ctl :: [String] -> IO (ExitCode, String, String)
ctl args = readProcessWithExitCode "systemctl" ("--no-pager" : args) ""

checked :: [String] -> IO String
checked args = do
  (code, out, err) <- ctl args
  unless (code == ExitSuccess) $ fail ("systemctl " ++ unwords args ++ ": " ++ err)
  pure out

property :: NS.Workload -> String -> IO Text
property ns name = T.strip . T.pack <$> checked ["show", "--value", "--property=" ++ name, unitName ns]

-- list-jobs reports 'waiting' until the companion's stop and stop-post
-- finish. In particular, a restart of the companion alone has no such job.
pending :: NS.Workload -> IO (Maybe Job)
pending ns = do
  rows <- map words . lines <$> checked ["list-jobs", "--plain", "--full", "--no-legend", unitName ns]
  case rows of
    [] -> pure Nothing
    [n : name : k : state : _] | name == unitName ns, k `elem` ["stop", "restart", "try-restart"], state == "waiting", Just j <- readMaybe n -> pure (Just (Job j (T.pack k)))
    _ -> pure Nothing

-- Normal system shutdown cannot wait for an etcd service being stopped in
-- the same transaction. systemd's regular graceful application stop applies.
shuttingDown :: IO Bool
shuttingDown = do
  (_, out, _) <- ctl ["is-system-running"]
  pure (words out == ["stopping"])

data Result = Result
  { operation :: Text,
    invocation :: Text,
    job :: Job,
    target :: Text,
    phase :: Text,
    reason :: String,
    single :: Bool
  }
  deriving (Show)

instance ToJSON Result where
  toJSON r =
    object
      [ "version" .= (1 :: Int),
        "operation" .= operation r,
        "invocation" .= invocation r,
        "job" .= number (job r),
        "action" .= kind (job r),
        "generation" .= target r,
        "phase" .= phase r,
        "reason" .= reason r,
        "singleton" .= single r
      ]

instance FromJSON Result where
  parseJSON = withObject "rollout result" $ \o -> do
    v <- o .: "version"
    unless (v == (1 :: Int)) $ fail "Unsupported rollout result"
    Result <$> o .: "operation" <*> o .: "invocation" <*> (Job <$> o .: "job" <*> o .: "action") <*> o .: "generation" <*> o .: "phase" <*> o .: "reason" <*> o .: "singleton"

loadResult :: NS.Workload -> IO (Maybe Result)
loadResult ns = traverse (decodeJson "rollout result") =<< readOptionalFile (file ns "result.json")

saveResult :: NS.Workload -> Result -> IO ()
saveResult ns = atomicWriteWithMode 0o644 (file ns "result.json") . BL.toStrict . encode

opOf :: Job -> IO Text
opOf j = do
  invocationId <- T.pack <$> getEnv "INVOCATION_ID"
  unless (lowerHex 32 invocationId) $ fail "Missing companion invocation ID"
  pure (invocationId <> "." <> T.pack (show (number j)))

request :: Turn.Action -> NS.Workload -> Result -> Maybe Text -> IO Turn.Reply
request action ns r = Turn.call . Turn.Request action ns (operation r) (invocation r)

-- The stamp's etcd cluster/revision changes whenever a participating replica
-- joins, including across registration renewal; expiry removes the stamp.
-- Quorum errors discard the observation, even while the mesh keeps routing.
type Observation = (Turn.Witness, Double)

observe :: NS.Workload -> Maybe Turn.Witness -> IO (Maybe Text)
observe ns found = case found of
  Nothing -> Nothing <$ removeIfExists path
  Just w -> do
    now <- getMonotonicTime
    previous <- readState 1 path :: IO (Maybe Observation)
    let began = case previous of
          Just (old, t) | old == w && t <= now -> t
          _ -> now
    when (previous /= Just (w, began)) $ atomicWritePrivate path (encodeState 1 (w, began))
    pure $ if now - began >= fromInteger (Turn.seconds w) then Just (Turn.signature w) else Nothing
  where
    path = file ns "singleton"

tryBegin :: NS.Workload -> Result -> Turn.Action -> IO (Either String Bool)
tryBegin ns r action = do
  seen <- readState 1 (file ns "singleton") :: IO (Maybe Observation)
  now <- getMonotonicTime
  let previous = do
        (w, since) <- seen
        if since <= now && now - since >= fromInteger (Turn.seconds w) then Just (Turn.signature w) else Nothing
  request action ns r previous >>= \case
    Turn.Granted only -> do
      unless only $ void (observe ns Nothing)
      pure (Right only)
    Turn.Waiting why w -> Left why <$ observe ns w
    Turn.Failed why -> Left why <$ observe ns Nothing

bounded :: Int -> IO a -> IO a
bounded seconds act =
  timeout (seconds * 1000000) act >>= maybe (fail ("Mesh admission timed out after " ++ show seconds ++ " seconds")) pure

superseded :: NS.Workload -> Result -> IO Bool
superseded ns r = do
  latest <- profile ns
  if generation latest == target r || synchronous latest
    then pure False
    else Deploy.superseded (NS.serviceName ns) (number (job r)) (invocation r)

drain :: NS.Workload -> IO ()
drain ns = do
  stop <- shuttingDown
  unless stop $ do
    asked <- pending ns
    forM_ asked $ \j -> optionalFile (profile ns) >>= mapM_ (takeTurn j)
  where
    takeTurn j settings = do
      inv <- property ns "InvocationID"
      unless (lowerHex 32 inv) $ fail "The running workload has no invocation ID"
      op <- opOf j
      serving <- isServing
      registered <- doesFileExist (Instance.registeredDirectory </> NS.serviceName ns)
      let start = Result op inv j (generation settings) "waiting" initialWait False
      -- Nothing to withdraw: a workload between crash restarts, or one that
      -- stops while no registration announces it.
      if not serving || (kind j == "stop" && not registered)
        then saveResult ns start {phase = "starting", reason = unannounced}
        else admit settings j start
    admit settings j start = do
      saveResult ns start
      let wait lastReason = do
            tryBegin ns start Turn.BeginDrain >>= \case
              Right only -> pure (Just only)
              Left _ | kind j == "stop" -> pure Nothing
              Left why -> do
                when (lastReason /= why) $ do
                  saveResult ns start {reason = why}
                  logLine why
                threadDelay 1000000
                obsolete <- if synchronous settings then pure False else superseded ns start
                -- A workload that ends while it waits, as one cut off by
                -- hand, has nothing left to withdraw either.
                still <- isServing
                if still && not obsolete then wait why else pure Nothing
      -- A stop goes ahead without a turn after a shorter wait: it holds up
      -- the deployment or shutdown that asked for it.
      let limit = if kind j == "stop" then min 60 (admissionTimeout settings) else admissionTimeout settings
      began <- getMonotonicTime
      -- The agent can restart during routing grace and lose its leased
      -- turn. Start a fresh withdrawal before running the application check.
      let withinBudget action = do
            now <- getMonotonicTime
            bounded (max 0 (limit - floor (now - began))) action
          sameJob = do
            still <- pending ns
            old <- property ns "InvocationID"
            pure (still == Just j && old == invocation start)
          withdraw =
            withinBudget (wait "") >>= \case
              Nothing -> pure Nothing
              Just only -> do
                saveResult ns start {phase = "draining", reason = "Published withdrawal", single = only}
                unless only $ threadDelay (drainSeconds settings * 1000000)
                current <- sameJob
                if kind j == "stop" || only || not current
                  then pure (Just only)
                  else
                    tryBegin ns start Turn.ValidateDrain >>= \case
                      Right False -> pure (Just only)
                      _ -> threadDelay 1000000 >> withdraw
      withdraw >>= \case
        Nothing -> do
          -- A superseded job still has a live process. Leave it unapproved
          -- even if the desired definition changes again before the guard.
          live <- isServing
          when (kind j == "stop" || not live) $
            saveResult ns start {phase = "starting", reason = unannounced}
        Just only -> do
          case restartCheck settings of
            commandPath : args | kind j /= "stop" -> do
              (code, out, err) <- withinBudget (readProcessWithExitCode commandPath args "")
              unless (code == ExitSuccess) $ fail ("Restart check failed: " ++ out ++ err)
            _ -> pure ()
          -- Bind the permission to this actual job and this invocation.
          current <- sameJob
          if current
            then saveResult ns start {phase = "starting", reason = "Routing grace complete", single = only}
            else do
              -- One that ended meanwhile withdraws nothing more, and no
              -- companion would give its turn back after it starts again.
              serving <- isServing
              when serving $ fail "Workload restart was superseded"
              void (request Turn.Release ns start Nothing)
              saveResult ns start {phase = "starting", reason = unannounced}
    isServing = (`elem` ["active", "reloading", "refreshing"]) <$> property ns "ActiveState"

-- An errored or killed drain helper can reach here with a leased grant.
-- Cancel in any case: returning a failure from ExecStop does not veto systemd's
-- waiting job. The retained result lets reconciliation release the exact grant
-- if etcd was unavailable during cancellation.
guardJob :: NS.Workload -> IO ()
guardJob ns = do
  stop <- shuttingDown
  unless stop $ pending ns >>= mapM_ guard
  where
    guard j = do
      op <- opOf j
      cached <- trySync (loadResult ns)
      let found = either (const Nothing) (mfilter ((== op) . operation)) cached
      removed <- profileRemoved ns
      if removed then mapM_ release found else check j op found
    release r =
      request Turn.Release ns r Nothing >>= \case
        Turn.Granted _ -> removeIfExists (file ns "result.json")
        _ -> do
          saveResult ns r {phase = "failed", reason = "Could not release a superseded restart"}
          -- Without a new companion, start the retry ourselves.
          removed <- profileRemoved ns
          when removed (arm ns)
    check j op found = do
      let result = case found of
            Just r -> pure r
            Nothing -> do
              inv <- property ns "InvocationID"
              settings <- profile ns
              pure (Result op inv j (generation settings) "waiting" "" False)
      status <- lookupEnv "SERVICE_RESULT"
      allowed <- case found of
        Just r | phase r == "starting" && reason r == unannounced -> pure (Right False)
        Just r | phase r == "starting" && status == Just "success" -> validate j (3 :: Int) r
        _ -> pure (Left "Drain hook timed out or failed")
      -- A newer deployment can roll back while this job waits for a
      -- reservation or runs its restart check. Only the still-blocked
      -- job is safe to cancel. Never cancel a manual restart.
      obsolete <- case found of
        Just r | kind j /= "stop" -> either (const False) id <$> trySync (superseded ns r)
        _ -> pure False
      case allowed of
        _
          | obsolete,
            Just r <- found ->
              cancel j >> release r
        Right _ -> pure ()
        -- Removing the workload or stopping it by hand is never vetoed. It
        -- goes ahead without a turn.
        Left why | kind j == "stop" -> do
          r <- result
          let unadmitted = r {phase = "failed", reason = "Stopped without a service turn: " ++ why}
          saveResult ns unadmitted
          logLine (unitName ns ++ ": " ++ reason unadmitted)
          void (request Turn.Release ns unadmitted Nothing)
        Left why -> do
          -- A failing independent oneshot is visible to the NixOS switch,
          -- which otherwise ignores systemd's canceled job result. It fails
          -- before the switch goes on, which waits for the job until then.
          failed <- report why result `finally` cancel j
          void (request Turn.Release ns failed Nothing)
    -- The agent can also restart after the drain hook, which costs the
    -- registration and the turn. The workload then withdraws again.
    validate j attempts r
      | phase r == "starting" && reason r == unannounced = pure (Right False)
      | otherwise = do
          inv <- property ns "InvocationID"
          if inv /= invocation r
            then pure (Left "Workload invocation changed")
            else
              tryBegin ns r Turn.ValidateDrain >>= \case
                Left why | kind j /= "stop" && attempts > 1 -> do
                  logLine (unitName ns ++ ": withdrawing again: " ++ why)
                  trySync (drain ns >> loadResult ns) >>= \case
                    Right (Just again) | operation again == operation r && phase again == "starting" -> validate j (attempts - 1) again
                    Right _ -> pure (Left why)
                    Left err -> pure (Left (describe err))
                decision -> pure decision
    report why result = do
      r <- result
      let failed = r {phase = "failed", reason = why ++ ": " ++ reason r}
      saveResult ns failed
      logLine ("Refused " ++ unitName ns ++ " " ++ show (job r) ++ ": " ++ reason failed)
      void (ctl ["start", "idr-mesh-roll-failed@" ++ unitName ns])
      pure failed
    -- A superseding transaction has a different ID. Cancel only the captured
    -- job and only while it is blocked by this companion.
    cancel j = do
      still <- pending ns
      when (still == Just j) $ void (checked ["cancel", show (number j)])

arm :: NS.Workload -> IO ()
arm ns =
  void (checked ["--no-block", "start", "idr-mesh-roll-finish@" ++ unitName ns])

-- The companion is armed again immediately. This separate oneshot waits
-- until the agent has published this invocation's health before release.
finish :: NS.Workload -> IO ()
finish ns = do
  readResult <- loadResult ns
  case readResult of
    Just r | phase r `elem` ["starting", "failed"] -> await r
    _ -> pure ()
  -- Prime a sole instance's grace period while it is already up.
  Turn.call (Turn.Request Turn.ObserveSingleton ns "observe" "" Nothing) >>= \case
    Turn.Waiting _ w -> void (observe ns w)
    _ -> void (observe ns Nothing)
  where
    await r = do
      current <- loadResult ns
      removed <- profileRemoved ns
      case current of
        -- Cancellation restores the old invocation's health. A concurrent
        -- probe update can invalidate that transaction after the guard ran.
        -- Once its restarts take no turns, a workload keeps none for a
        -- replacement that is not ready yet.
        Just same
          | operation same == operation r && (phase same == "failed" || removed && phase same == "starting") ->
              request Turn.Release ns same Nothing >>= \case
                Turn.Granted _ ->
                  when removed $ do
                    latest <- loadResult ns
                    when (any ((== operation same) . operation) latest) $ removeIfExists (file ns "result.json")
                _ -> threadDelay 1000000 >> await same
        Just same | operation same == operation r && phase same == "starting" -> do
          inv <- property ns "InvocationID"
          if not (lowerHex 32 inv) || inv == invocation r
            then threadDelay 1000000 >> await r
            else
              request Turn.FinishDrain ns r {invocation = inv} Nothing >>= \case
                Turn.Granted _ -> do
                  -- Don't overwrite a newly queued request.
                  latest <- loadResult ns
                  when (maybe False (\x -> operation x == operation r && phase x == "starting") latest) $
                    saveResult ns r {phase = "ready", reason = "Replacement serving"}
                  void (ctl ["reset-failed", "idr-mesh-roll-failed@" ++ unitName ns])
                _ -> threadDelay 1000000 >> await r
        _ -> pure ()

-- Only a canceled synchronous deployment changing the running definition
-- leaves a failed unit. A later start/rollback can clear this verdict.
verdict :: NS.Workload -> IO ()
verdict ns = do
  r <- loadResult ns
  settings <- profile ns
  running <- runningDefinition ns
  case r of
    Just result
      | synchronous settings
          && phase result == "failed"
          && target result == generation settings
          && running /= Just (generation settings) ->
          fail (reason result)
    _ -> pure ()

-- A queued deployment can return as soon as admission has to wait for
-- another replica. Ignore the report of any other job on the same unit.
waiting :: String -> Int -> IO Bool
waiting name jobId = do
  ns <- either fail pure (NS.parseService name)
  result <- loadResult ns
  pure (any (\r -> number (job r) == jobId && phase r == "waiting" && reason r /= initialWait) result)

initialWait :: String
initialWait = "Waiting for a service turn"

-- The reason recorded for a restart or stop that had nothing to withdraw.
unannounced :: String
unannounced = "Nothing to withdraw"
