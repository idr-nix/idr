{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The companion is ordered after the main unit: while its stop command runs,
-- the main unit's stop/restart job is still waiting in systemd's queue. A
-- failed ExecStop alone would let that job proceed. ExecStopPost cancels its
-- exact numeric job unless both admission and the final ownership check pass.
module IDR.Mesh.Rolling (commands) where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, void, when)
import Data.Aeson hiding (Result)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Common.Readiness (rolloutDefinition)
import IDR.Mesh.Common
import IDR.Mesh.Identity (lowerHex)
import IDR.Mesh.Instance qualified as Instance
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Rolling.Turn qualified as Turn
import IDR.Mesh.UnitState (UnitState (..), unitState)
import Options.Applicative hiding (action)
import System.Directory (doesFileExist)
import System.Environment (getEnv, lookupEnv)
import System.Exit
import System.FilePath ((</>))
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
      run "arm" "Arm a workload's restart companion" arm,
      run "drain" "Wait for this unit's maintenance turn and its routing grace" drain,
      run "guard" "Allow the queued job or explicitly cancel it" guardJob,
      run "finish" "Release a completed or canceled operation" finish,
      run "stage" "Stage an asynchronous request after systemd has loaded the generation" stage,
      run "worker" "Restart a running workload when its staged definition changes" worker,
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

profile :: NS.Workload -> IO Settings
profile ns = readJson ("/etc/idr-mesh/rolling" </> NS.serviceName ns ++ ".json")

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

drain :: NS.Workload -> IO ()
drain ns = do
  stop <- shuttingDown
  unless stop $ do
    asked <- pending ns
    mapM_ takeTurn asked
  where
    takeTurn j = do
      settings <- profile ns
      inv <- property ns "InvocationID"
      unless (lowerHex 32 inv) $ fail "The running workload has no invocation ID"
      op <- opOf j
      serving <- isServing
      registered <- doesFileExist (Instance.registeredDirectory </> NS.serviceName ns)
      let start = Result op inv j (generation settings) "waiting" "Waiting for a service turn" False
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
                -- A workload that ends while it waits, as one cut off by
                -- hand, has nothing left to withdraw either.
                still <- isServing
                if still then wait why else pure Nothing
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
        Nothing -> saveResult ns start {phase = "starting", reason = unannounced}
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
-- Cancel first: returning a failure from ExecStop does not veto systemd's
-- waiting job. The retained result lets reconciliation release the exact grant
-- if etcd was unavailable during cancellation.
guardJob :: NS.Workload -> IO ()
guardJob ns = do
  stop <- shuttingDown
  unless stop $ pending ns >>= mapM_ guard
  where
    guard j = do
      op <- opOf j
      status <- lookupEnv "SERVICE_RESULT"
      cached <- trySync (loadResult ns)
      let found = either (const Nothing) id cached
      allowed <- case found of
        Just r | operation r == op && phase r == "starting" && reason r == unannounced -> pure (Right False)
        Just r | operation r == op && phase r == "starting" && status == Just "success" -> do
          inv <- property ns "InvocationID"
          if inv == invocation r
            then tryBegin ns r Turn.ValidateDrain
            else pure (Left "Workload invocation changed")
        _ -> pure (Left "Drain hook timed out or failed")
      case allowed of
        Right _ -> pure ()
        -- Removing the workload or stopping it by hand is never vetoed. It
        -- goes ahead without a turn.
        Left why | kind j == "stop" -> do
          inv <- property ns "InvocationID"
          settings <- profile ns
          let r = case found of
                Just old | operation old == op -> old
                _ -> Result op inv j (generation settings) "waiting" "" False
              unadmitted = r {phase = "failed", reason = "Stopped without a service turn: " ++ why}
          saveResult ns unadmitted
          logLine (unitName ns ++ ": " ++ reason unadmitted)
          void (request Turn.Release ns unadmitted Nothing)
        Left why -> do
          -- A superseding transaction has a different ID. Cancel only the
          -- captured job and only while it is blocked by this companion.
          still <- pending ns
          when (still == Just j) $ void (checked ["cancel", show (number j)])
          inv <- property ns "InvocationID"
          settings <- profile ns
          let r = case found of
                Just old | operation old == op -> old
                _ -> Result op inv j (generation settings) "waiting" "" False
              failed = r {phase = "failed", reason = why ++ ": " ++ reason r}
          saveResult ns failed
          logLine ("Canceled " ++ unitName ns ++ " " ++ show j ++ ": " ++ reason failed)
          -- A failing independent oneshot is visible to the NixOS switch,
          -- which otherwise ignores systemd's canceled job result.
          void (ctl ["start", "idr-mesh-roll-failed@" ++ unitName ns])
          void (request Turn.Release ns failed Nothing)

arm :: NS.Workload -> IO ()
arm ns =
  void (checked ["--no-block", "start", "idr-mesh-roll-finish@" ++ unitName ns])

-- The companion is armed again immediately. This separate oneshot waits
-- until the agent has published this invocation's health before release.
finish :: NS.Workload -> IO ()
finish ns = do
  readResult <- loadResult ns
  case readResult of
    Just r | phase r == "starting" -> await r
    Just r | phase r == "failed" -> void (request Turn.Release ns r Nothing)
    _ -> pure ()
  -- Prime a sole instance's grace period while it is already up.
  Turn.call (Turn.Request Turn.ObserveSingleton ns "observe" "" Nothing) >>= \case
    Turn.Waiting _ w -> void (observe ns w)
    _ -> void (observe ns Nothing)
  where
    await r = do
      current <- loadResult ns
      case current of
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

-- Written by a unit restarted by the switch, after daemon-reload. A worker
-- in a different transaction takes care of long-running deployment restarts.
stage :: NS.Workload -> IO ()
stage ns = do
  settings <- profile ns
  atomicWritePrivate (file ns "desired") (encodeState 1 (generation settings))

worker :: NS.Workload -> IO ()
worker ns = loop Nothing
  where
    loop given = do
      result <- trySync (apply given)
      next <- case result of
        Left err -> given <$ (logLine (describe err) >> threadDelay 4000000)
        Right kept -> pure kept
      threadDelay 1000000
      loop next
    -- A definition given up on, as its replacement's credential was unreadable.
    apply given = do
      wanted <- readState 1 (file ns "desired")
      settings <- profile ns
      current <- runningDefinition ns
      -- A rollback can request a previously applied generation while another
      -- one is running.
      case wanted of
        Just g | generation settings == g && current /= Just g -> restart g given
        _ -> pure (if isJust current then Nothing else given)
    restart g given = do
      -- One running invocation on both sides of the credential read, each seen
      -- with its state at once: a start or an exit in between can leave none.
      before <- unitState (NS.serviceName ns)
      running <- runningDefinition ns
      after <- unitState (NS.serviceName ns)
      let seen unit = (unitActive unit, unitInvocation unit)
          -- An explicitly stopped service stays stopped.
          steady = case (before, after) of
            (Just b, Just a) -> unitActive b == "active" && isJust (unitInvocation b) && seen b == seen a
            _ -> False
      -- Only while the credential stays unreadable.
      let unreadable = if isJust running then Nothing else given
      if running == Just g || not steady || unreadable == Just g
        then pure unreadable
        else do
          -- The drain companion holds the restart until its turn: make sure
          -- that it runs. One that ran before its rollouts applied has none
          -- and restarts once without a turn, as when a synchronous
          -- deployment enables them. Neither job replaces a queued stop,
          -- which the companion may hold.
          when (isJust running) $ void (checked ["--job-mode=fail", "start", "idr-mesh-drain@" ++ unitName ns])
          -- Starting it can wait for a restart that someone else asked for.
          again <- unitState (NS.serviceName ns)
          if fmap seen again /= fmap seen before
            then pure unreadable
            else do
              outcome <- ctl ["--job-mode=fail", "try-restart", unitName ns]
              case outcome of
                (ExitSuccess, _, _) -> pure ()
                (_, _, why) -> logLine ("Background rollout failed: " ++ why)
              restarted <- runningDefinition ns
              case (outcome, restarted) of
                _ | restarted == Just g -> pure Nothing
                -- Restarting again would not make it readable.
                ((ExitSuccess, _, _), Nothing) -> do
                  logLine ("Cannot read the definition that " ++ unitName ns ++ " started with; not restarting it again for it")
                  pure (Just g)
                -- Back off after a canceled restart, e.g. when no turn was free.
                _ -> unreadable <$ threadDelay 30000000

-- The reason recorded for a restart or stop that had nothing to withdraw.
unannounced :: String
unannounced = "Nothing to withdraw"
