-- Starts agentgateway, and a new one for each request whose startup settings
-- the serving one cannot apply. Where processes may overlap, the new one
-- starts beside the serving one, which is told to end its connections and
-- exit once the new one is ready; one that fails while starting, or is not
-- ready within 50 seconds and is stopped, leaves the previous one serving, and
-- the request fails. Where they may not, the serving one exits first, and a
-- new one of the other kind waits for the ports that it leaves. The kernel
-- decides; see Kernel.agda.
module IDR.Agentgateway.Supervisor.Run
  ( run,
    Request (..),
    Outcome (..),
  )
where

import Control.Concurrent (Chan, forkIO, newChan, readChan, writeChan)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Agentgateway.Supervisor.Ports (lingering, listening)
import IDR.Agentgateway.Supervisor.Runtime
import IDR.Agentgateway.Supervisor.Socket (forward, newForwarder, ready)
import IDR.Agentgateway.Supervisor.Types
import IDR.Common.File (readOptionalFile, removeIfExists)
import IDR.Common.Log (describe, logLine, trySync)
import MAlonzo.Code.IDR.Agentgateway.Supervisor.Foreign (decideExit, decideLaunch, decideProgress)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.Environment (getEnv, getEnvironment)
import System.Exit (ExitCode (..), exitFailure, exitSuccess)
import System.FilePath ((</>))
import System.Posix.Signals (Handler (Catch), installHandler, sigKILL, sigTERM, signalProcess)
import System.Process (CreateProcess (env), ProcessHandle, getPid, proc, waitForProcess, withCreateProcess)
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

-- A process that is starting for a request, and whether it took too long and
-- was stopped.
-- It runs what is installed when it starts, which a request that failed
-- meanwhile no longer tells.
data Start = Start {asked :: Request, number :: Int, begun :: Double, abandoned :: Bool, sharing :: Bool, launched :: Text}

data Exited = Exited Int Int

-- The ports that the processes told to exit listened on, whether they shared
-- them, and since when a new process waits for them.
data Vacated = Vacated {ports :: [Int], shared :: Bool, since :: Maybe Double}

-- What a stop leaves for the next start in the state directory, as
-- vacated.json: the ports of the processes that it ended, and their kind.
-- The runtime directory goes with the stop.
data Remembered = Remembered Int [Int] Bool

instance FromJSON Remembered where
  parseJSON = withObject "vacated ports" $ \o -> Remembered <$> o .: "version" <*> o .: "ports" <*> o .: "shared"

leftFile :: IO FilePath
leftFile = (</> "vacated.json") <$> getEnv "STATE_DIRECTORY"

-- A stop records the ports before its processes end their connections.
leave :: State -> IO ()
leave state = void . trySync $ do
  processes <- catMaybes <$> mapM (maybe (pure Nothing) getPid . snd) (running state)
  taken <- listening (map fromIntegral processes)
  file <- leftFile
  BL.writeFile file (encode (object ["version" .= (1 :: Int), "ports" .= taken, "shared" .= shares state]))

-- The ports that the previous stop left, once.
recall :: IO (Maybe Vacated)
recall =
  either (const Nothing) id
    <$> trySync
      ( do
          file <- leftFile
          written <- readOptionalFile file
          removeIfExists file
          pure $ case written >>= either (const Nothing) Just . eitherDecodeStrict' of
            Just (Remembered 1 taken kind) -> Just (Vacated taken kind Nothing)
            _ -> Nothing
      )

data State = State
  { -- The request to start a process for, and the one that a process is
    -- starting for.
    pending :: Maybe Request,
    starting :: Maybe Start,
    seen :: Maybe Text,
    -- The startup settings of the newest process that started, its number,
    -- and when.
    current :: Maybe Text,
    newest :: Maybe Int,
    settled :: Double,
    -- Whether the serving process was told to exit for the pending request.
    retiring :: Bool,
    -- Whether the newest process that started shares its listeners' ports.
    shares :: Bool,
    next :: Int,
    running :: [(Int, Maybe ProcessHandle)],
    vacated :: Maybe Vacated
  }

-- Starts a process, which reports its exit status. agentgateway logs to the
-- journal under its own name, and has its sockets in a directory of its own.
launch :: Runtime -> Chan Exited -> Int -> IO (Maybe ProcessHandle)
launch run'@(Runtime root) exits process = do
  (program, arguments) <- command root
  found <- settings root
  let sockets = processDirectory run' process
  removePathForcibly sockets
  createDirectoryIfMissing True sockets
  inherited <- getEnvironment
  own <- Map.insert "IDR_AGENTGATEWAY_PROCESS" sockets <$> variables run' Installed found
  let agentgateway =
        (proc "systemd-cat" (["--identifier=agentgateway", program] ++ arguments ++ ["-f", root </> "config.json"]))
          { env = Just (Map.toList (Map.union own (Map.fromList inherited)))
          }
  started <- newChan
  void . forkIO $ do
    ended <- trySync . withCreateProcess agentgateway $ \_ _ _ handle -> do
      writeChan started (Just handle)
      waitForProcess handle
    case ended of
      Right status -> writeChan exits . Exited process $ case status of
        ExitSuccess -> 0
        ExitFailure code -> code
      -- One that could not be started failed as one that exited at once.
      Left failure -> do
        logLine ("agentgateway process " ++ show process ++ " could not be started: " ++ describe failure)
        writeChan started Nothing
        writeChan exits (Exited process 127)
  readChan started

-- Tells a process to end its connections and exit. It may have exited
-- meanwhile, and its process be gone.
signal :: Bool -> Maybe ProcessHandle -> IO ()
signal kill handle = forM_ handle $ \found -> void (trySync (getPid found >>= mapM_ (signalProcess (if kill then sigKILL else sigTERM))))

answer :: Runtime -> Request -> Bool -> Text -> IO ()
answer (Runtime root) asked' succeeded text = put (BL.toStrict (encode (Outcome (request asked') succeeded text))) (root </> "outcome")

run :: Runtime -> IO ()
run runtime'@(Runtime root) = do
  exits <- newChan
  forwarder <- newForwarder
  -- The service's stop reaches this process alone, which tells the others.
  stopping <- newIORef False
  void (installHandler sigTERM (Catch (writeIORef stopping True)) Nothing)
  first <- fingerprint runtime' root Installed
  left <- recall
  time <- now
  loop exits forwarder stopping State {pending = Just (Request "start" first), starting = Nothing, seen = Nothing, current = Nothing, newest = Nothing, settled = time - 60, retiring = False, shares = False, next = 0, running = [], vacated = left}
  where
    loop exits forwarder stopping state = do
      stop <- readIORef stopping
      if stop
        then finish exits state
        else requests exits forwarder state >>= exited exits >>= progress forwarder >>= messages >>= loop exits forwarder stopping

    -- Every process ends its connections, within the time that its
    -- configuration gives it, and the service's stop bounds.
    finish :: Chan Exited -> State -> IO ()
    finish exits state = do
      leave state
      forM_ (running state) (signal False . snd)
      let wait left = unless (null left) $ do
            Exited process _ <- readChan exits
            wait (filter ((/= process) . fst) left)
      wait (running state)
      exitSuccess

    -- One process starts at a time, and settles before the next.
    requests exits forwarder state = do
      time <- now
      found <- settings root
      let same = fmap wanted (pending state) == current state && isJust (current state)
          -- Two processes serve at once only when both share the ports.
          beside = overlap found && shares state && not (retiring state)
      case (decideLaunch (isJust (pending state)) (isJust (starting state)) same beside (null (running state)) (retiring state) (time - settled state >= 2), pending state) of
        (Served, Just asked') -> do
          -- The statistics' address is no startup setting of the process.
          failed <- forward runtime' forwarder (stats found)
          answer runtime' asked' (isNothing failed) (maybe "" T.pack failed)
          pure state {pending = Nothing}
        (Launch, Just asked') -> do
          -- A process of the other kind cannot bind the ports that connections
          -- of the one that exited still take, and waits a while for them.
          blocked <- case vacated state of
            Just gone | shared gone /= overlap found && maybe True ((< fromIntegral vacating) . (time -)) (since gone) -> lingering (ports gone)
            _ -> pure False
          if blocked
            then do
              when (isNothing (vacated state >>= since)) $
                logLine ("agentgateway waits up to " ++ show vacating ++ " seconds until the connections that the previous process closed release its ports, which a process of the other kind cannot bind meanwhile")
              pure state {vacated = fmap (\gone -> gone {since = Just (fromMaybe time (since gone))}) (vacated state)}
            else do
              installed <- fingerprint runtime' root Installed
              handle <- launch runtime' exits (next state)
              pure state {pending = Nothing, retiring = False, starting = Just (Start asked' (next state) time False (overlap found) installed), running = running state ++ [(next state, handle)], next = next state + 1, vacated = Nothing}
        (Retire, _) -> do
          logLine "agentgateway ends its connections and exits, as the new startup settings need a new process and two cannot serve at once"
          processes <- catMaybes <$> mapM (maybe (pure Nothing) getPid . snd) (running state)
          taken <- listening (map fromIntegral processes)
          forM_ (running state) (signal False . snd)
          -- It serves no request's settings any more, also not a later one's.
          pure state {retiring = True, current = Nothing, vacated = Just (Vacated taken (shares state) Nothing)}
        _ -> pure state

    -- Waits a while for a process to exit.
    exited exits state = do
      found <- timeout (if isJust (starting state) then 200000 else 1000000) (readChan exits)
      pure (state, found)

    progress forwarder (state, found) = case starting state of
      Nothing -> pure (state, found)
      Just start -> do
        serves <- ready runtime' (number start)
        time <- now
        case decideProgress serves (abandoned start) (time - begun start > 50) of
          Started -> do
            put (BC.pack (show (number start))) (root </> "serving")
            put (TE.encodeUtf8 (launched start)) (root </> "current")
            -- The statistics' address follows the process that serves.
            failed <- settings root >>= forward runtime' forwarder . stats
            -- The older ones end their connections and exit.
            forM_ (running state) $ \(process, handle) -> when (process /= number start) (signal False handle)
            answer runtime' (asked start) (isNothing failed) (maybe "" T.pack failed)
            pure (state {current = Just (launched start), newest = Just (number start), shares = sharing start, settled = time, starting = Nothing}, found)
          Abandon -> do
            signal True (lookup (number start) (running state) >>= id)
            let failed = "agentgateway process " <> shown (number start) <> " was not ready within 50 seconds and was stopped."
            logLine (T.unpack failed)
            answer runtime' (asked start) False failed
            pure (state {starting = Just start {abandoned = True}}, found)
          Wait -> pure (state, found)

    messages (state, Nothing) = requested state
    messages (state, Just (Exited process status)) = do
      let left = state {running = filter ((/= process) . fst) (running state)}
          role = case starting left of
            Just start | number start == process -> if abandoned start then Abandoned else Starting
            _ | newest left == Just process -> Newest
            _ -> Older
          cleared = case starting left of
            Just start | number start == process -> left {starting = Nothing}
            _ -> left
      following <- case (decideExit role (null (running left)) (status == 0) (retiring left), starting left) of
        (FailService, _) -> do
          -- Start afresh: the service manager restarts this service.
          logLine ("agentgateway process " ++ show process ++ " failed with status " ++ show status ++ " while starting; stopping")
          unanswered left ("agentgateway process " <> shown process <> " failed with status " <> shown status <> " while starting, and no other serves; the service fails.")
          exitFailure
        (Refuse, Just start) -> do
          let failed = "agentgateway process " <> shown process <> " failed with status " <> shown status <> " while starting. The previous one still serves, with what it accepts of the new configuration."
          logLine (T.unpack failed)
          answer runtime' (asked start) False failed
          pure cleared
        (StopService success, _) -> do
          logLine ("agentgateway process " ++ show process ++ " exited with status " ++ show status ++ "; stopping")
          -- A process that is starting has nothing to serve yet.
          forM_ (running left) (signal True . snd)
          unanswered left ("The serving agentgateway process " <> shown process <> " exited with status " <> shown status <> "; the service ends.")
          if success then exitSuccess else exitFailure
        (Report, _) -> logLine ("Draining agentgateway process " ++ show process ++ " exited with status " ++ show status) >> pure cleared
        _ -> pure cleared
      requested following

    -- The requests that wait for an answer fail, as the service ends.
    unanswered state what = do
      forM_ (pending state) $ \asked' -> answer runtime' asked' False what
      forM_ (starting state) $ \start -> unless (abandoned start) (answer runtime' (asked start) False what)

    requested state = do
      written <- readOptionalFile (root </> "requested")
      pure $ case written >>= either (const Nothing) Just . eitherDecodeStrict' of
        Just asked' | Just (request asked') /= seen state -> state {seen = Just (request asked'), pending = Just asked'}
        _ -> state

    shown :: Int -> Text
    shown = T.pack . show
