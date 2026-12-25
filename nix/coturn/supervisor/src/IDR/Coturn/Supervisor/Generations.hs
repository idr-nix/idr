-- turnserver runs in generations: each in a slot with its own ports, of which
-- the current one takes new flows, which the switch helper sends to it, and
-- the others keep their allocations. A generation runs on its own, outside
-- the supervisor's processes, so that a supervisor that restarts finds it
-- again.
module IDR.Coturn.Supervisor.Generations
  ( Context (..),
    Phase (..),
    Generation (..),
    isCurrent,
    isDraining,
    isStopping,
    liveSlots,
    saveGenerations,
    loadGenerations,
    running,
    launch,
    switchTo,
    signalAll,
    terminate,
    kill,
    generationAllocations,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (filterM, forM, forM_, void, when)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson.Types (Parser)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (catMaybes, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Coturn.Supervisor.Base
import IDR.Coturn.Supervisor.Metrics (Exporter, allocations, healthy, scrape)
import IDR.Coturn.Supervisor.Network (Addresses (..), linkAddress, listenerAddresses)
import IDR.Coturn.Supervisor.Settings
import IDR.Sip.Stored (Stored (..), cached, store, stored)
import Network.Socket qualified as Socket
import Network.Socket.ByteString qualified as SocketBytes
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnvironment)
import System.FilePath ((</>))
import System.IO (IOMode (ReadWriteMode), withFile)
import System.Posix.Signals (Signal, sigKILL, sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, waitForProcess)
import System.Timeout (timeout)

-- What the supervisor works with: its directories, the configuration
-- directory, and a client of the generations' exporters.
data Context = Context {at :: Paths, from :: FilePath, exporter :: Exporter}

-- What a generation does: the current one takes new flows; one that drains
-- keeps its allocations; one that stops was told to end, at a time.
data Phase = Current | Draining | Stopping Integer deriving (Eq)

-- A turnserver in a slot: its process, when that started (in clock ticks
-- after boot, which tells it from a later process of the same number), the
-- first port of the slots when it started, the configuration that it started
-- with, since when it is current or drains, and how many looks in a row
-- found it without allocations.
data Generation = Generation
  { slot :: Slot,
    portBase :: Int,
    pid :: ProcessID,
    started :: Integer,
    config :: Text,
    since :: Integer,
    phase :: Phase,
    emptyLooks :: Int
  }

instance FromJSON Generation where
  parseJSON = withObject "generation" $ \o -> do
    state' <- o .: "state" :: Parser Text
    stopped <- o .:? "stopped"
    found <- case (state', stopped) of
      ("current", _) -> pure Current
      ("draining", _) -> pure Draining
      ("stopping", Just at') -> pure (Stopping at')
      _ -> fail "no state of a generation"
    Generation
      <$> o .: "slot"
      <*> o .: "portBase"
      <*> (fromInteger <$> o .: "pid")
      <*> o .: "started"
      <*> o .: "config"
      <*> o .: "since"
      <*> pure found
      <*> o .:? "emptyLooks" .!= 0

instance ToJSON Generation where
  toJSON generation =
    object $
      [ "slot" .= slot generation,
        "portBase" .= portBase generation,
        "pid" .= toInteger (pid generation),
        "started" .= started generation,
        "config" .= config generation,
        "since" .= since generation,
        "emptyLooks" .= emptyLooks generation
      ]
        ++ case phase generation of
          Current -> ["state" .= ("current" :: Text)]
          Draining -> ["state" .= ("draining" :: Text)]
          Stopping at' -> ["state" .= ("stopping" :: Text), "stopped" .= at']

isCurrent, isDraining, isStopping :: Generation -> Bool
isCurrent = (== Current) . phase
isDraining = (== Draining) . phase
isStopping generation = case phase generation of
  Stopping _ -> True
  _ -> False

-- The slots that take traffic, with their first ports: all but those that
-- stop.
liveSlots :: [Generation] -> [(Slot, Int)]
liveSlots = map (\generation -> (slot generation, portBase generation)) . filter (not . isStopping)

saveGenerations :: Paths -> [Generation] -> IO ()
saveGenerations at' = store (runtime at' </> "generations.json")

-- When a process started, in clock ticks after boot: field 22 of its stat,
-- after the name in parentheses, which may hold anything.
processStart :: ProcessID -> IO (Maybe Integer)
processStart process = do
  read' <- trySync (readOptionalFile ("/proc" </> show process </> "stat"))
  pure $ case read' of
    Right (Just stat) ->
      let fields = BC.words (BC.drop 1 (snd (BC.breakEnd (== ')') stat)))
       in case drop 19 fields of
            value : _ | Just (ticks, rest) <- BC.readInteger value, BS.null rest -> Just ticks
            _ -> Nothing
    _ -> Nothing

-- Whether the generation's process still runs: one that has ended, also
-- when another took its number since, does not.
running :: Generation -> IO Bool
running generation = (== Just (started generation)) <$> processStart (pid generation)

-- The generations of the supervisor before this one, which go on. When that
-- one was of another version, whose file this one does not read, they are
-- found again from their slots' pid files, as draining: their
-- configurations are unknown, so a new generation takes over.
loadGenerations :: Context -> Gateway -> IO [Generation]
loadGenerations context gateway = do
  listed <- stored (runtime (at context) </> "generations.json")
  case listed of
    Stored found -> filterM running found
    _ -> do
      time <- seconds
      found <- fmap catMaybes . forM (slotsOf gateway) $ \of' -> do
        process <- pidFile (at context) of'
        case process of
          Nothing -> pure Nothing
          Just found' -> do
            start <- processStart found'
            -- Their ports are those of the gateway now, as far as known.
            pure (fmap (\ticks -> Generation of' (slotPorts gateway) found' ticks "" time Draining 0) start)
      when (not (null found)) $ logLine "the coturn generations were found again from their pid files: the supervisor before this one was of another version"
      pure found

pidFile :: Paths -> Slot -> IO (Maybe ProcessID)
pidFile at' of' = do
  written <- trySync (readOptionalFile (slotDirectory at' of' </> "turnserver.pid"))
  pure $ case written of
    Right (Just found) | Just (number, _) <- BC.readInteger (BC.strip found), number > 1 -> Just (fromInteger number)
    _ -> Nothing

-- Starts a generation in a slot with its configuration, and waits until it
-- serves: its exporter answers, and its listeners take a STUN request or a
-- connection. It runs in a session of its own, which the service manager
-- adopts, with its output in the journal under the slot's name.
launch :: Context -> Gateway -> Addresses -> Slot -> Text -> IO (Either String Generation)
launch context gateway addresses of' text = do
  let directory = slotDirectory (at context) of'
      conf = directory </> "turnserver.conf"
  createDirectoryIfMissing False directory
  target <- privateFile conf
  write Atomic (Just 0o600) target (TE.encodeUtf8 text)
  removeIfExists (directory </> "turnserver.pid")
  inherited <- getEnvironment
  let tag = T.unpack (unit gateway) ++ "-slot" ++ show of'
      environment = filter ((`notElem` ["NOTIFY_SOCKET", "LISTEN_FDS", "LISTEN_PID", "LISTEN_FDNAMES"]) . fst) inherited
      command = (proc "setsid" ["--fork", "systemd-cat", "--identifier=" ++ tag, turnserver gateway, "-c", conf]) {env = Just environment}
  -- setsid returns once it has forked; what runs holds none of this
  -- program's pipes.
  forked <- trySync . withFile "/dev/null" ReadWriteMode $ \nowhere -> do
    (_, _, _, handle) <- createProcess command {std_in = UseHandle nowhere, std_out = UseHandle nowhere, std_err = UseHandle nowhere}
    waitForProcess handle
  let errors = either describe (const "") forked
  process <- waitFor 20 (pidFile (at context) of')
  case process of
    Nothing -> pure (Left ("turnserver in slot " ++ show of' ++ " did not start" ++ if null (trim errors) then "" else ": " ++ trim errors))
    Just found -> do
      start <- processStart found
      case start of
        Nothing -> pure (Left ("turnserver in slot " ++ show of' ++ " exited at once; see the journal of " ++ tag))
        Just ticks -> do
          time <- seconds
          let generation = Generation of' (slotPorts gateway) found ticks "" time Current 0
          ready <- waitFor 60 (serving generation)
          if isJust ready
            then pure (Right generation)
            else do
              stillRunning <- running generation
              when stillRunning $ kill generation
              pure (Left ("turnserver in slot " ++ show of' ++ " does not serve; see the journal of " ++ tag))
  where
    -- Half a second apart, while the generation runs.
    waitFor :: Int -> IO (Maybe a) -> IO (Maybe a)
    waitFor left look = do
      found <- look
      case found of
        Just _ -> pure found
        Nothing
          | left <= 1 -> pure Nothing
          | otherwise -> threadDelay 500000 >> waitFor (left - 1) look
    serving generation = do
      alive' <- running generation
      if not alive'
        then pure Nothing
        else do
          exported <- healthy (exporter context) (slotPort (slotPorts gateway) of' Prometheus)
          probes <- sequence probes'
          pure (if exported && and probes then Just () else Nothing)
    probes' = concatMap probesAt (listenerAddresses gateway (meshAddress addresses) (if inMesh gateway then [] else linkAddress addresses))
    probesAt host =
      [stun host (slotPort (slotPorts gateway) of' Listening) | stunProbe gateway, isJust (udp (listeners gateway))]
        ++ [connects host (slotPort (slotPorts gateway) of' Listening) | isJust (tcp (listeners gateway))]
        ++ [connects host (slotPort (slotPorts gateway) of' TlsListening) | isJust (tls (listeners gateway))]

-- Whether a STUN Binding request to the address and port gets its answer.
stun :: Text -> Int -> IO Bool
stun host port = either (const False) id <$> trySync (withAddress Socket.Datagram host port exchange)
  where
    exchange socket address = do
      transaction <- getRandomBytes 12 :: IO ByteString
      let request = BS.pack [0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42] <> transaction
      void (SocketBytes.sendTo socket request address)
      answer <- timeout 1000000 (SocketBytes.recv socket 2048)
      pure $ case answer of
        Just bytes -> BS.take 2 bytes == BS.pack [0x01, 0x01] && BS.take 12 (BS.drop 8 bytes) == transaction
        Nothing -> False

-- Whether a TCP connection to the address and port opens.
connects :: Text -> Int -> IO Bool
connects host port = either (const False) id <$> trySync (withAddress Socket.Stream host port (\socket address -> isJust <$> timeout 1000000 (Socket.connect socket address)))

withAddress :: Socket.SocketType -> Text -> Int -> (Socket.Socket -> Socket.SockAddr -> IO Bool) -> IO Bool
withAddress kind host port use = do
  let hints = Socket.defaultHints {Socket.addrSocketType = kind, Socket.addrFlags = [Socket.AI_NUMERICHOST, Socket.AI_NUMERICSERV]}
  found <- Socket.getAddrInfo (Just hints) (Just (T.unpack host)) (Just (show port))
  case found of
    info : _ -> bracket (Socket.openSocket info) Socket.close (\socket -> use socket (Socket.addrAddress info))
    [] -> pure False

data Applied = Applied Integer

instance FromJSON Applied where
  parseJSON = withObject "applied switch" $ \o -> Applied <$> o .: "id"

-- Makes a slot the current one: the switch helper sends new flows to it.
-- Returns whether the helper did so in time.
switchTo :: Paths -> Slot -> [(Slot, Int)] -> IO Bool
switchTo at' to live = do
  request <- microseconds
  store (runtime at' </> "switch") (object ["current" .= to, "live" .= [object ["slot" .= of', "base" .= base] | (of', base) <- live], "id" .= request])
  let wait :: Int -> IO Bool
      wait 0 = logLine ("the switch to slot " ++ show to ++ " did not apply") >> pure False
      wait left = do
        state' <- cached (switchApplied at')
        case state' of
          Just (Applied done) | done == request -> pure True
          _ -> threadDelay 250000 >> wait (left - 1)
  wait 120

signalAll :: Signal -> [Generation] -> IO ()
signalAll signal generations = forM_ generations $ \generation -> do
  alive' <- running generation
  when alive' $ void (trySync (signalProcess signal (pid generation)))

terminate, kill :: Generation -> IO ()
terminate generation = signalAll sigTERM [generation]
kill generation = signalAll sigKILL [generation]

-- A generation's allocations, or nothing when its exporter does not answer.
generationAllocations :: Context -> Gateway -> Generation -> IO (Maybe Integer)
generationAllocations context gateway generation = do
  text <- scrape (exporter context) (slotPort (portBase generation) (slot generation) Prometheus) (prometheusPath gateway)
  pure (text >>= allocations)
