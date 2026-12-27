-- Starts Envoy, and a new Envoy for each request whose configuration the
-- serving one cannot apply: it takes over the listeners while the previous
-- one drains its connections and exits. A new Envoy that fails while starting,
-- or does not start within its time and is stopped, leaves the previous one
-- serving, and the request fails. Envoy then starts no other until the
-- service restarts. The kernel decides; see Kernel.agda.
module IDR.Envoy.Supervisor.Run
  ( run,
    Request (..),
    Outcome (..),
  )
where

import Control.Concurrent (Chan, forkIO, newChan, readChan, writeChan)
import Control.Monad (forM_, void)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Envoy.Supervisor.Admin (serving)
import IDR.Envoy.Supervisor.Endpoints (withEndpointUpdates)
import IDR.Envoy.Supervisor.Runtime
import IDR.Envoy.Supervisor.Signer qualified as Signer
import IDR.Envoy.Supervisor.Types
import MAlonzo.Code.IDR.Envoy.Supervisor.Foreign (decideExit, decideLaunch, decideProgress)
import System.Exit (ExitCode (..), exitFailure, exitSuccess)
import System.FilePath ((</>))
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (ProcessHandle, getPid, proc, waitForProcess, withCreateProcess)
import System.Timeout (timeout)

-- A request to run the installed configuration, which the fingerprint tells.
data Request = Request {request :: Text, wanted :: Text}

instance FromJSON Request where
  parseJSON = withObject "request" $ \o -> Request <$> o .: "id" <*> o .: "fingerprint"

instance ToJSON Request where
  toJSON (Request asked print') = object ["id" .= asked, "fingerprint" .= print']

-- The answer to a request.
data Outcome = Outcome {answered :: Text, ok :: Bool, message :: Text}

instance FromJSON Outcome where
  parseJSON = withObject "outcome" $ \o -> Outcome <$> o .: "request" <*> o .: "ok" <*> o .: "message"

instance ToJSON Outcome where
  toJSON (Outcome asked succeeded text) = object ["request" .= asked, "ok" .= succeeded, "message" .= text]

-- An Envoy that is starting for a request, and whether it took too long and
-- was stopped.
data Start = Start {asked :: Request, number :: Int, process :: Maybe ProcessHandle, begun :: Double, abandoned :: Bool}

data Exited = Exited Int Int

data State = State
  { -- The request to start an Envoy for, and the one that an Envoy is
    -- starting for.
    pending :: Maybe Request,
    starting :: Maybe Start,
    seen :: Maybe Text,
    -- The configuration of the newest Envoy that started, its epoch, and when.
    current :: Maybe Text,
    newest :: Maybe Int,
    settled :: Double,
    -- Why no new Envoy can start.
    stuck :: Maybe Text,
    epoch :: Int,
    -- The running Envoys' restart epochs.
    running :: [Int],
    attempts :: Int,
    retried :: Double
  }

-- Starts an Envoy, which reports its exit status. Envoy logs to the journal
-- under its own name.
launch :: Runtime -> Chan Exited -> Int -> Int -> IO (Maybe ProcessHandle)
launch (Runtime root) exits base restart = do
  (program, arguments) <- command root
  let envoy = proc "systemd-cat" (["--identifier=envoy", program] ++ arguments ++ ["--config-path", root </> "envoy.json", "--base-id", show base, "--restart-epoch", show restart])
  started <- newChan
  void . forkIO $ do
    ended <- trySync . withCreateProcess envoy $ \_ _ _ handle -> do
      writeChan started (Just handle)
      waitForProcess handle
    case ended of
      Right status -> writeChan exits . Exited restart $ case status of
        ExitSuccess -> 0
        ExitFailure code -> code
      -- One that could not be started failed as one that exited at once.
      Left failure -> do
        logLine ("Envoy of restart epoch " ++ show restart ++ " could not be started: " ++ describe failure)
        writeChan started Nothing
        writeChan exits (Exited restart 127)
  readChan started

answer :: Runtime -> Request -> Bool -> Text -> IO ()
answer (Runtime root) asked' succeeded text = put (BL.toStrict (encode (Outcome (request asked') succeeded text))) (root </> "outcome")

run :: Runtime -> FilePath -> Int -> IO ()
run runtime'@(Runtime root) directory base = do
  -- Envoy's certificates for names it learns as clients ask for them.
  void (forkIO (Signer.serve runtime'))
  exits <- newChan
  first <- fingerprint runtime' directory Installed
  time <- now
  withEndpointUpdates runtime' $ loop exits State {pending = Just (Request "start" first), starting = Nothing, seen = Nothing, current = Nothing, newest = Nothing, settled = time - 60, stuck = Nothing, epoch = 0, running = [], attempts = 0, retried = time - 60}
  where
    loop exits state = requests exits state >>= exited exits >>= progress >>= messages exits >>= loop exits

    -- One Envoy starts at a time, and settles before the next.
    requests exits state = do
      time <- now
      let same = fmap wanted (pending state) == current state && isJust (current state)
          ready = time - settled state >= 2 && time - retried state >= 1
      case (decideLaunch (isJust (pending state)) (isJust (starting state)) same (isJust (stuck state)) ready, pending state) of
        (Served, Just asked') -> answer runtime' asked' True "" >> pure state {pending = Nothing}
        (Refused, Just asked') -> answer runtime' asked' False (fromMaybe "" (stuck state)) >> pure state {pending = Nothing}
        (Launch, Just asked') -> do
          handle <- launch runtime' exits base (epoch state)
          pure state {pending = Nothing, starting = Just (Start asked' (epoch state) handle time False), running = running state ++ [epoch state], epoch = epoch state + 1}
        _ -> pure state

    -- Waits a while for an Envoy to exit.
    exited exits state = do
      found <- timeout (if isJust (starting state) then 200000 else 1000000) (readChan exits)
      pure (state, found)

    -- A new Envoy that started may already have ended the previous one.
    progress (state, found) = case starting state of
      Nothing -> pure (state, found)
      Just start -> do
        serves <- (== Just (number start)) <$> serving runtime'
        time <- now
        seconds <- startupTimeout
        case decideProgress serves (abandoned start) (time - begun start > fromIntegral seconds) of
          Started -> do
            answer runtime' (asked start) True ""
            put (TE.encodeUtf8 (wanted (asked start))) (root </> "current")
            pure (state {current = Just (wanted (asked start)), newest = Just (number start), settled = time, starting = Nothing, attempts = 0}, found)
          Abandon -> do
            -- Stopping it mid-start leaves the shared state as a failure
            -- does. SIGTERM would make it end the serving Envoy too.
            -- It may have exited meanwhile, and its process be gone.
            forM_ (process start) $ \handle -> void (trySync (getPid handle >>= mapM_ (signalProcess sigKILL)))
            failed <- stick (asked start) (running state /= [number start]) ("Envoy of restart epoch " <> shown (number start) <> " did not start within " <> shown seconds <> " seconds and was stopped.")
            pure (state {stuck = Just failed, starting = Just start {abandoned = True}}, found)
          Wait -> pure (state, found)

    messages _ (state, Nothing) = requested state
    messages _ (state, Just (Exited restart status)) = do
      time <- now
      let left = state {running = filter (/= restart) (running state)}
          role = case starting left of
            Just start | number start == restart -> if abandoned start then Abandoned else Starting
            _ | newest left == Just restart -> Newest
            _ -> Older
          early = time - settled left < 5 && attempts left < 10
      next <- case (decideExit role (null (running left)) (status == 0) early, starting left) of
        -- The failed epoch had no successor, so the next takes its number.
        (Reuse, _) -> pure left {epoch = restart, starting = Nothing}
        (FailService, _) -> do
          -- Start afresh: the service manager restarts this service.
          logLine ("Envoy of restart epoch " ++ show restart ++ " failed with status " ++ show status ++ " while starting; stopping")
          exitFailure
        (Retry, Just start) -> pure left {attempts = attempts left + 1, retried = time, pending = Just (asked start), epoch = restart, starting = Nothing}
        (Stick, Just start) -> do
          -- The failed Envoy's initialization never ends, which every other
          -- one waits for. It may also have taken over the admin interface.
          failed <- stick (asked start) True ("Envoy of restart epoch " <> shown restart <> " failed with status " <> shown status <> " while starting.")
          pure left {stuck = Just failed, epoch = restart, starting = Nothing}
        (StopService success, _) -> do
          -- The older ones no longer accept connections.
          logLine ("Envoy of restart epoch " ++ show restart ++ " exited with status " ++ show status ++ "; stopping")
          if success then exitSuccess else exitFailure
        (Report, _) -> logLine ("Draining Envoy of restart epoch " ++ show restart ++ " exited with status " ++ show status) >> pure left
        _ -> pure left
      requested next

    -- The request fails, and so does every later one.
    stick asked' serves what = do
      let failed
            | serves = what <> " The previous one still serves, with the resources of the new configuration that it accepts. No other Envoy can start until the service restarts, which closes its connections."
            | otherwise = what
      logLine (T.unpack failed)
      answer runtime' asked' False failed
      put (TE.encodeUtf8 failed) (root </> "stuck")
      pure failed

    requested state = do
      written <- readOptionalFile (root </> "requested")
      pure $ case written >>= either (const Nothing) Just . eitherDecodeStrict' of
        Just asked' | Just (request asked') /= seen state -> state {seen = Just (request asked'), pending = Just asked'}
        _ -> state

    shown :: Int -> Text
    shown = T.pack . show
