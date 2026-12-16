-- Runs Cilium's CNI plugin on the host for the runtime of an isolated
-- worker. The worker's network namespace belongs to the host, so only the
-- host can create a Pod's link in it. The worker asks for one attachment at
-- a time and names no path, configuration or program of the host.
module Main (main) where

import Control.Concurrent (forkFinally, threadDelay, threadWaitReadSTM)
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.Aeson hiding (Key)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B8
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word64)
import Decision
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), listIfPresent, optionalFile, privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (limitDescriptors)
import IDR.Common.State (decodeJson, encodeState, readJson, readState)
import Kernel
import MAlonzo.Code.Policy (decide, orphan)
import Metrics (Sample (Sample))
import Metrics qualified
import Network.Socket (Socket, accept, close, withFdSocket)
import Plugin hiding (Settings (..))
import Plugin qualified
import Registration
import System.Directory (createDirectoryIfMissing, renameFile)
import System.Environment (getArgs)
import System.FilePath (takeDirectory, takeExtension, takeFileName, (<.>), (</>))
import System.INotify (EventVariety (CloseWrite, MoveIn, MoveOut), addWatch, initINotify, killINotify)
import System.INotify qualified as INotify
import System.Posix.Files (createSymbolicLink, readSymbolicLink)
import System.Posix.IO (closeFd)
import System.Posix.Process (ProcessTimes (..), getProcessTimes)
import System.Posix.Signals (Handler (Catch), installHandler, sigTERM)
import System.Posix.Types (Fd)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Systemd.Daemon (getActivatedSockets)
import System.Timeout (timeout)
import Wire

data Settings = Settings
  { cilium :: Plugin.Settings,
    registration :: FilePath,
    -- The directory that the worker sees, and the plugin to offer there.
    view :: FilePath,
    client :: FilePath,
    records :: FilePath,
    metrics :: Maybe FilePath
  }
  deriving (Generic)

instance FromJSON Settings

-- Kept from before the plugin starts until the deletion succeeds.
data Entry = Entry
  { sandbox :: Sandbox,
    interface :: Interface,
    pod :: Pod,
    network :: Name,
    cookie :: Word64,
    generation :: Text,
    result :: Maybe Value
  }
  deriving (Generic)

instance FromJSON Entry

instance ToJSON Entry

type Key = (Sandbox, Interface)

data Env = Env
  { settings :: Settings,
    entries :: TVar (Map Key Entry),
    -- Sandboxes with a request in progress.
    busy :: TVar (Set Sandbox),
    active :: TVar Int,
    -- The generation that the last authorized request belonged to.
    generations :: TVar (Maybe Text),
    -- Asks for a comparison of the conflist and the records.
    stale :: TVar Bool,
    measured :: Metrics.Metrics,
    changed :: TVar Bool
  }

main :: IO ()
main = do
  limitDescriptors
  settings <-
    getArgs >>= \case
      [file] -> readJson file
      _ -> fail "usage: idr-cilium-broker SETTINGS"
  listener <-
    getActivatedSockets >>= \case
      Just [one] -> pure one
      _ -> fail "The broker needs its socket from systemd"
  stopped <- newTVarIO False
  _ <- installHandler sigTERM (Catch (atomically (writeTVar stopped True))) Nothing
  env <-
    Env settings
      <$> (load settings.records >>= newTVarIO)
      <*> newTVarIO Set.empty
      <*> newTVarIO 0
      <*> newTVarIO Nothing
      <*> newTVarIO True
      <*> Metrics.new
      <*> newTVarIO True
  offer settings
  withAsync (maintain env) $ \maintenance -> do
    link maintenance
    withAsync (forM_ settings.metrics (report env)) $ \reporter -> do
      link reporter
      serve env stopped listener

load :: FilePath -> IO (Map Key Entry)
load directory = do
  files <- listIfPresent directory
  found <- forM [f | f <- files, takeExtension f == ".json"] $ \f -> readState 1 (directory </> f)
  pure (Map.fromList [(key e, e) | Just e <- found])

key :: Entry -> Key
key e = (e.sandbox, e.interface)

recordFile :: Settings -> Key -> FilePath
recordFile settings (s, i) = settings.records </> T.unpack (sandboxText s <> "-" <> interfaceText i) <.> "json"

-- The runtime finds the plugin at a path that stays the same, so that an
-- update leaves the runtime's configuration alone.
offer :: Settings -> IO ()
offer settings = do
  let path = settings.view </> "bin" </> "cilium-cni"
  current <- optionalFile (readSymbolicLink path)
  unless (current == Just settings.client) $ do
    removeIfExists (path <.> "new")
    createSymbolicLink settings.client (path <.> "new")
    renameFile (path <.> "new") path

-- Requests in excess wait in the socket's queue.
capacity :: Int
capacity = 64

-- After a stop, systemd keeps the socket and the next broker serves what
-- waits there. Requests that were accepted get their answer first.
serve :: Env -> TVar Bool -> Socket -> IO ()
serve env stopped listener = do
  next <- bracket (withFdSocket listener (threadWaitReadSTM . fromIntegral)) snd $ \(readable, _) ->
    atomically $
      (False <$ (readTVar stopped >>= check))
        `orElse` (True <$ (readTVar env.active >>= check . (< capacity) >> readable))
  if next
    then do
      trySync (accept listener) >>= \case
        Left e -> logLine ("Could not accept a request: " ++ describe e) >> threadDelay 1000000
        Right (conn, _) -> do
          atomically (modifyTVar' env.active (+ 1) >> writeTVar env.changed True)
          void . forkFinally (answer env conn) $ \outcome -> do
            either (logLine . describe) pure outcome
            close conn
            atomically (modifyTVar' env.active (subtract 1) >> writeTVar env.changed True)
      serve env stopped listener
    else atomically (readTVar env.active >>= check . (== 0))

answer :: Env -> Socket -> IO ()
answer env conn = do
  begin <- getMonotonicTime
  began <- newTVarIO begin
  name <- newTVarIO "unknown"
  let start = getMonotonicTime >>= atomically . writeTVar began
  -- Closing a connection with an unread request would drop the answer.
  outcome <- trySync . bracket (fromMaybe (BS.empty, Nothing) <$> timeout 10000000 (receive conn)) (mapM_ closeFd . snd) $ \(message, fd) ->
    withWorker env.settings.registration $ \worker -> do
      authorize worker conn
      noticeGeneration env worker.generation
      request <- either (throwIO . Refusal) pure (parseRequest message)
      atomically (writeTVar name (title request))
      case request of
        Version -> run env.settings.cilium (Simple "VERSION")
        Status -> run env.settings.cilium (Simple "STATUS")
        Act command a -> exclusively env a.sandbox (start >> attachment env worker command a fd)
  (label, reply) <- case outcome of
    Right reply
      | reply.status == 0 -> pure ("success" :: String, reply)
      | otherwise -> pure ("failure", reply)
    Left e
      | Just (Unavailable reason) <- fromException e -> pure ("unavailable", tryAgain reason)
      | Just (Refusal reason) <- fromException e -> pure ("refused", refused reason)
      | otherwise -> pure ("refused", refused (describe e))
  end <- getMonotonicTime
  command <- readTVarIO name
  started <- readTVarIO began
  when (label /= "success") . logLine $ command ++ ": " ++ label ++ ": " ++ T.unpack (T.take 500 reply.output)
  atomically (Metrics.observe env.measured (Sample command label (started - begin) (end - begin)))
  -- The runtime may have given up. It deletes the sandbox then.
  void (trySync (send conn (BL.toStrict (encode reply)) Nothing))
  where
    title = \case
      Version -> "version"
      Status -> "status"
      Act Add _ -> "add"
      Act Check _ -> "check"
      Act Delete _ -> "del"

noticeGeneration :: Env -> Text -> IO ()
noticeGeneration env current = atomically $ do
  known <- readTVar env.generations
  when (known /= Just current) $ writeTVar env.generations (Just current) >> writeTVar env.stale True

exclusively :: Env -> Sandbox -> IO a -> IO a
exclusively env s = bracket_ claim release
  where
    claim = atomically $ do
      others <- readTVar env.busy
      check (Set.notMember s others)
      writeTVar env.busy (Set.insert s others)
    release = atomically (modifyTVar' env.busy (Set.delete s))

attachment :: Env -> Worker -> Command -> Attachment -> Maybe Fd -> IO Reply
attachment env worker command a fd = do
  unless (isJust fd == isJust a.network) $ throwIO (Refusal "a namespace needs both its name and its descriptor")
  mine <- maybe (pure True) (owns worker) fd
  unless mine $ throwIO (Refusal "the network namespace does not belong to the worker")
  token <- traverse cookie fd
  -- Deciding and claiming the namespace is one step.
  (decision, known) <- atomically $ do
    table <- readTVar env.entries
    let known = Map.lookup (a.sandbox, a.interface) table
        relation = case token of
          Nothing -> Missing
          Just c
            | Just c == fmap (.cookie) known -> Recorded
            | any ((== c) . (.cookie)) table -> Claimed
            | otherwise -> Free
        state = case known of
          Nothing -> None
          Just e | isJust e.result -> Attached
          Just _ -> Pending
        decision = decide command state relation (maybe False same known)
    when (decision == Create) . forM_ (record token) $ \e -> writeTVar env.entries (Map.insert (key e) e table)
    pure (decision, known)
  let delete = plugin Delete Nothing
      addition = do
        reply <- plugin Add Nothing
        when (reply.status == 0) $ do
          value <- decodeJson "Cilium's result" (TE.encodeUtf8 reply.output)
          forM_ (record token) $ \e -> store env e {result = Just value}
        pure reply
  case decision of
    Create -> do
      forM_ (record token) (store env) `onException` atomically (modifyTVar' env.entries (Map.delete (a.sandbox, a.interface)))
      addition
    -- The outcome of the earlier attempt is unknown.
    Repair -> do
      logLine ("Attaching sandbox " ++ T.unpack (sandboxText a.sandbox) ++ " again after an incomplete attempt")
      reply <- delete
      if reply.status == 0 then addition else pure reply
    Reuse -> do
      let previous = known >>= (.result)
      reply <- plugin Check previous
      pure (if reply.status == 0 then Reply 0 (maybe "" text previous) else reply)
    Verify -> plugin Check (known >>= (.result))
    Remove -> do
      reply <- delete
      when (reply.status == 0) $ forget env (a.sandbox, a.interface)
      pure reply
    Refuse -> throwIO (Refusal "the sandbox, its Pod or its network namespace differs from the attachment on record")
  where
    same e = case command of
      Delete -> and [T.null given || given == held | (given, held) <- [(a.pod.namespace, e.pod.namespace), (a.pod.name, e.pod.name), (a.pod.uid, e.pod.uid)]]
      _ -> a.pod == e.pod && worker.generation == e.generation && Just e.network == a.network
    record token = do
      c <- token
      file <- a.network
      pure (Entry a.sandbox a.interface a.pod file c worker.generation Nothing)
    text = TE.decodeUtf8 . BL.toStrict . encode
    plugin verb previous = case (fd, a.network) of
      (Just raw, Just file) -> do
        -- Cilium records the file name. Keep the runtime's.
        let path = env.settings.cilium.pins </> T.unpack (sandboxText a.sandbox) </> T.unpack (nameText file)
        withPin path raw (run env.settings.cilium (On verb a (Just path) previous))
      _ -> run env.settings.cilium (On verb a Nothing previous)

store :: Env -> Entry -> IO ()
store env e = do
  file <- privateFile (recordFile env.settings (key e))
  write Atomic (Just 0o600) file (encodeState 1 e)
  atomically (modifyTVar' env.entries (Map.insert (key e) e))

forget :: Env -> Key -> IO ()
forget env k = do
  removeIfExists (recordFile env.settings k)
  atomically (modifyTVar' env.entries (Map.delete k))

-- Keeps the worker's copy of the conflist current, and removes attachments
-- whose worker is gone. The interval recovers missed events and retries.
maintain :: Env -> IO ()
maintain env = bracket initINotify killINotify $ \inotify -> do
  let directory = takeDirectory env.settings.cilium.configuration
  createDirectoryIfMissing True directory
  _ <- addWatch inotify [MoveIn, MoveOut, INotify.Delete, CloseWrite] (B8.pack directory) (const (atomically (writeTVar env.stale True)))
  forever $ do
    trySync (publish env.settings) >>= either (logLine . ("Could not offer the network configuration: " ++) . describe) pure
    trySync (sweep env) >>= either (logLine . ("Could not remove orphaned attachments: " ++) . describe) pure
    void . timeout 60000000 $ atomically (readTVar env.stale >>= check)
    atomically (writeTVar env.stale False)

-- The agent's own file is for root alone.
publish :: Settings -> IO ()
publish settings = do
  let target = settings.view </> "cni" </> takeFileName settings.cilium.configuration
  offered <- readOptionalFile settings.cilium.configuration
  current <- readOptionalFile target
  case offered of
    Nothing -> removeIfExists target
    Just contents -> case usable contents of
      Left reason -> removeIfExists target >> fail reason
      Right () -> unless (current == offered) $ do
        file <- privateFile target
        write Atomic (Just 0o644) file contents

sweep :: Env -> IO ()
sweep env = do
  -- An ADD reads the registration before it records its attachment. Read in
  -- the opposite order so a new worker's ADD cannot look like an orphan of
  -- the worker it replaced.
  table <- readTVarIO env.entries
  registered <- withWorker env.settings.registration (pure . Just . (.generation)) `catch` \(Unavailable _) -> pure Nothing
  forM_ [e | e <- Map.elems table, orphan registered e.generation] $ \old -> exclusively env old.sandbox $ do
    held <- Map.lookup (key old) <$> readTVarIO env.entries
    when (fmap (.cookie) held == Just old.cookie) $ do
      reply <- run env.settings.cilium (On Delete (Of old.sandbox old.interface old.pod Nothing) Nothing Nothing)
      let name = T.unpack (sandboxText old.sandbox)
      if reply.status == 0
        then do
          forget env (key old)
          atomically (Metrics.reaped env.measured >> writeTVar env.changed True)
          logLine ("Removed sandbox " ++ name ++ " of earlier worker namespaces")
        else logLine ("Could not remove sandbox " ++ name ++ ": " ++ T.unpack (T.take 500 reply.output))

report :: Env -> FilePath -> IO ()
report env path = forever $ do
  atomically (readTVar env.changed >>= check >> writeTVar env.changed False)
  result <- trySync $ do
    tick <- fromIntegral <$> getSysVar ClockTick
    times <- getProcessTimes
    let seconds a b = realToFrac (a + b) / (tick :: Double)
    contents <- atomically $ do
      running <- readTVar env.active
      held <- Map.size <$> readTVar env.entries
      Metrics.render env.measured running held (seconds times.userTime times.systemTime, seconds times.childUserTime times.childSystemTime)
    file <- privateFile path
    write Atomic (Just 0o644) file contents
  either (logLine . ("Could not write metrics: " ++) . describe) pure result
  threadDelay 10000000
