-- Kamailio runs in generations: each in a slot with its own ports, of which
-- the current one takes new connections, calls and UDP flows, which the
-- switch helper sends to it, and the others drain their connections.
module IDR.Sip.Supervisor.Generations
  ( Generation (..),
    Phase (..),
    isCurrent,
    isDraining,
    isStopping,
    HealthState (..),
    Health,
    saveGenerations,
    loadGenerations,
    liveSlots,
    promote,
    switchTo,
    announce,
    stop,
    endKamailio,
    publicConnections,
    startGeneration,
    lonely,
    checkHealth,
    restoreHealth,
    loadDialogs,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (bracket_)
import Control.Monad (filterM, foldM, forM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (Parser)
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (logLine, trySync)
import IDR.Sip.Network (Network (..))
import IDR.Sip.Stored (Stored (..), cached, store, stored)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Config
import IDR.Sip.Supervisor.Gateway
import IDR.Sip.Supervisor.Lookup
import IDR.Sip.Supervisor.Rpc
import Network.HTTP.Client
import Network.HTTP.Types.Status (statusCode)
import System.Directory (removePathForcibly)
import System.FilePath (takeFileName, (</>))
import System.Posix.Files (getSymbolicLinkStatus, isDirectory, readSymbolicLink)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Timeout (timeout)

-- What a generation does: the current one takes new traffic; one that
-- drains keeps its connections; one that stops was told to end, at a time.
data Phase = Current | Draining | Stopping Integer deriving (Eq)

-- A Kamailio in a slot: its main process, the configuration it started
-- with, and since when it is current or drains.
data Generation = Generation {slot :: Slot, pid :: ProcessID, config :: Text, since :: Integer, phase :: Phase}

instance FromJSON Generation where
  parseJSON = withObject "generation" $ \o -> do
    state' <- o .: "state" :: Parser Text
    stopped <- o .:? "stopped"
    found <- case (state', stopped) of
      ("current", _) -> pure Current
      ("draining", _) -> pure Draining
      ("stopping", Just at') -> pure (Stopping at')
      _ -> fail "no state of a generation"
    Generation <$> o .: "slot" <*> (fromInteger <$> o .: "pid") <*> o .: "config" <*> o .: "since" <*> pure found

instance ToJSON Generation where
  toJSON generation =
    object $
      ["slot" .= slot generation, "pid" .= toInteger (pid generation), "config" .= config generation, "since" .= since generation]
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

saveGenerations :: Paths -> [Generation] -> IO ()
saveGenerations at' = store (runtime at' </> "generations.json")

-- The generations of a supervisor that this one replaced, which go on. When
-- that one was of another version, whose file this one does not read, as
-- after an update or a return to an earlier version, they are found again
-- from what runs: each slot's Kamailio, of which the one that RPC without a
-- slot reaches is current. Their configurations are unknown, so a new
-- generation replaces the current one.
loadGenerations :: Paths -> IO [Generation]
loadGenerations at' = do
  listed <- stored (runtime at' </> "generations.json")
  case listed of
    Stored found -> filterM (alive . pid) found
    _ -> do
      time <- seconds
      link <- either (const "") id <$> trySync (readSymbolicLink (runtime at' </> "kamailio.ctl"))
      found <- fmap concat . forM slots $ \of' -> do
        written <- either (const Nothing) id <$> trySync (readOptionalFile (slotDirectory at' of' </> "kamailio.pid"))
        let process = written >>= fmap (fromInteger . fst) . BC.readInteger . BC.dropWhile (== ' ')
            current = link == slotDirectory at' of' </> "kamailio.ctl"
        running <- maybe (pure False) alive process
        pure [Generation of' found' "" time (if current then Current else Draining) | Just found' <- [process], running]
      unless (null found) $ logLine "the Kamailio generations were found again from what runs: the supervisor before this one was of another version"
      pure found

-- The slots that take traffic: all but those that stop.
liveSlots :: [Generation] -> [Slot]
liveSlots = map slot . filter (not . isStopping)

shown :: (Show a) => a -> Text
shown = T.pack . show

-- What the current generation alone does, or stops doing: registrations at
-- providers, NAT pings of phones and checks of trunks' servers, public UDP
-- that it sends from the gateway's port. The run loop repeats it, also for those
-- that drain, which a command that failed reaches then.
promote :: Context -> Slot -> Bool -> IO ()
promote context to current = forM_ [["uac.reg_active", value], ["nathelper.enable_ping", value], ["htable.seti", "gen", "checks", value]] $ \command -> do
  result <- rpcAt (at context) to command
  unless (succeeded result) $
    logLine (T.unpack (T.unwords (take 1 command)) ++ " " ++ T.unpack value ++ " failed for the Kamailio in slot " ++ show to ++ ": " ++ T.unpack (T.strip (errors result)))
  where
    value = if current then "1" else "0"

data Applied = Applied Integer

instance FromJSON Applied where
  parseJSON = withObject "applied switch" $ \o -> Applied <$> o .: "id"

-- Makes a slot the current generation: the switch helper sends new
-- connections, calls and UDP flows to it, and RPC without a slot reaches it.
-- Returns whether the helper did so in time.
switchTo :: Context -> Slot -> [Slot] -> IO Bool
switchTo context to live = do
  let paths' = at context
  request <- (floor :: Double -> Integer) . (* 1000000) . realToFrac <$> getPOSIXTime
  store (runtime paths' </> "switch") (object ["current" .= to, "live" .= live, "id" .= request])
  let applied = "/run" </> (takeFileName (dropSlash (runtime paths')) ++ "-switch") </> "applied"
      wait :: Int -> IO Bool
      wait 0 = logLine ("the switch to slot " ++ show to ++ " did not apply") >> pure False
      wait left = do
        state' <- cached applied
        case state' of
          Just (Applied done) | done == request -> do
            replaceLink (slotDirectory paths' to </> "kamailio.ctl") (runtime paths' </> "kamailio.ctl")
            -- The client registrations that the gateway starts with next time;
            -- the directory of an older version gives way.
            let registrations' = state paths' </> "registrations"
            entry <- trySync (getSymbolicLinkStatus registrations')
            when (either (const False) isDirectory entry) (removePathForcibly registrations')
            replaceLink (slotRegistrations paths' to) registrations'
            pure True
          _ -> threadDelay 500000 >> wait (left - 1)
  wait 60
  where
    dropSlash = reverse . dropWhile (== '/') . reverse

-- Tells every generation which ones live, so that each sends what belongs
-- to a connection of another one there.
announce :: Context -> [Generation] -> IO ()
announce context generations = forM_ generations $ \generation -> forM_ slots $ \other ->
  rpcAt (at context) (slot generation) ["htable.seti", "gen", "live:" <> shown (slotPort (first context) other), if other `elem` liveSlots generations then "1" else "0"]

-- Tells generations which one is current, which those that drain send
-- public UDP from.
announceCurrent :: Context -> [Generation] -> Slot -> IO ()
announceCurrent context generations current = forM_ generations $ \generation ->
  rpcAt (at context) (slot generation) ["htable.sets", "gen", "current", "s:" <> shown (slotPort (first context) current)]

-- Ends a Kamailio that did not stop when asked: its main process and the
-- processes that this started, which would go on without it.
endKamailio :: ProcessID -> IO ()
endKamailio process = do
  listed <- trySync (readOptionalFile ("/proc" </> show process </> "task" </> show process </> "children"))
  let children = case listed of
        Right (Just found) -> [fromInteger child | Just (child, _) <- map BC.readInteger (BC.words found)]
        _ -> []
  forM_ (process : children) (void . trySync . signalProcess sigKILL)

-- Stops generations: the helper first sends their ports to the current one,
-- then they end. Their slots are free once they have exited.
stop :: Context -> [Generation] -> [Slot] -> Slot -> IO [Generation]
stop context generations stopped current = do
  time <- seconds
  let updated = [if slot generation `elem` stopped then generation {phase = Stopping time} else generation | generation <- generations]
  saveGenerations (at context) updated
  announce context updated
  void (switchTo context current (liveSlots updated))
  forM_ (filter ((`elem` stopped) . slot) updated) $ \generation -> do
    logLine ("the Kamailio in slot " ++ show (slot generation) ++ " stops")
    void (trySync (signalProcess sigTERM (pid generation)))
  pure updated

-- Public connections of a generation: those not on the mesh address.
publicConnections :: Context -> Slot -> IO (Maybe Int)
publicConnections context of' = do
  listed <- rpcAt (at context) of' ["core.tcp_list"]
  let own = canonical (mesh (network context))
  pure $
    if succeeded listed
      then Just (length [() | found <- after "dst_ip: " (output listed), canonical (T.takeWhile (not . (`elem` (" \n\t\r" :: String))) found) /= own])
      else Nothing

-- Tells the current generation to load the dialogs in the gateway's Valkey that
-- it does not have, which others left.
loadDialogs :: Context -> Slot -> IO ()
loadDialogs context to = void (rpcAt (at context) to ["htable.seti", "gen", "load", "1"])

-- The state of an application's instance, as the dispatcher takes it.
data HealthState = Active | Inactive deriving (Eq)

-- By the instance's URI.
type Health = Map Text HealthState

stateText :: HealthState -> Text
stateText Active = "a"
stateText Inactive = "i"

-- The instances with an HTTP check, with their dispatcher sets and checks.
checkedInstances :: Gateway -> IO [(Instance, Text, String)]
checkedInstances gateway =
  concat
    <$> forM
      [(named, app, check) | (named, app) <- Map.toList (apps gateway), Just check <- [health app]]
      ( \(named, app, check) -> do
          listed <- instances named app
          pure [(found, appSet app, "http://[" ++ T.unpack (address found) ++ "]:" ++ show (healthPort check) ++ T.unpack (healthPath check)) | found <- listed]
      )

-- HTTP health checks of applications that have them, as dispatcher states.
-- With `refresh`, every state is set again on every slot; one that was
-- known stays so when that fails.
checkHealth :: Context -> Health -> [Slot] -> Bool -> IO Health
checkHealth context previous to refresh = do
  gateway <- settings (directory context)
  wanted <- checkedInstances gateway
  manager <- newManager (managerSetProxy noProxy defaultManagerSettings) {managerResponseTimeout = responseTimeoutMicro 2000000}
  -- At once, so that instances that do not answer hold up nothing else,
  -- but 64 at a time.
  limit <- newQSem 64
  checked <- forConcurrently wanted $ \(found, set, url) -> bracket_ (waitQSem limit) (signalQSem limit) $ do
    -- A connection for each check, closed after its answer, which is the
    -- instance's own: no redirect is followed.
    answered <- timeout 2000000 (trySync (parseRequest url >>= \asked -> httpNoBody asked {requestHeaders = [("Connection", "close")], redirectCount = 0} manager))
    pure $ case answered of
      Just (Right response) | statusCode (responseStatus response) == 200 -> (uri found, set, Active)
      _ -> (uri found, set, Inactive)
  -- A slot that does not answer in time gets no more states in this pass,
  -- which would each wait for it.
  let check (states, quiet) (named, set, found) = do
        let unchanged = Map.lookup named previous == Just found
        (known, quiet') <-
          if unchanged && not refresh
            then pure (True, quiet)
            else
              foldM
                ( \(taken, silenced) other ->
                    if other `elem` silenced
                      then pure (False, silenced)
                      else do
                        result <- rpcAt (at context) other ["dispatcher.set_state", stateText found, set, named]
                        -- timeout's code for an RPC that took too long.
                        pure (taken && succeeded result, [other | code result == 124] ++ silenced)
                )
                (True, quiet)
                to
        -- A state that could not be set is set again next time.
        pure (if known || unchanged then Map.insert named found states else states, quiet')
  fst <$> foldM check (Map.empty, []) checked

-- After the instance list was loaded, which leaves those with an HTTP check
-- inactive, their last known states. Returns the states it set: once the
-- generation does not answer in time, it sets no more, which would each wait
-- for it, and the next checks set them.
restoreHealth :: Context -> Health -> Slot -> IO Health
restoreHealth context known to = do
  gateway <- settings (directory context)
  wanted <- checkedInstances gateway
  let restore (restored, quiet) (found, set, _) = case Map.lookup (uri found) known of
        Just state' | not quiet -> do
          result <- rpcAt (at context) to ["dispatcher.set_state", stateText state', set, uri found]
          pure (if succeeded result then Map.insert (uri found) state' restored else restored, code result == 124)
        _ -> pure (restored, quiet)
  fst <$> foldM restore (Map.empty, False) wanted

-- Copies what the checks found of trunks' servers from the Kamailio of one
-- slot to another's: those that are down, as "<host>|<URI>", and each
-- checked trunk's.
copyChecks :: Context -> Slot -> Slot -> IO ()
copyChecks context from to = do
  down <- htableEntries <$> rpcAt (at context) from ["htable.dump", "down"]
  forM_ down $ \entry -> rpcAt (at context) to ["htable.seti", "down", "s:" <> entryName entry, "1"]
  servers <- htableEntries <$> rpcAt (at context) from ["htable.dump", "servers"]
  forM_ servers $ \entry -> rpcAt (at context) to ["htable.sets", "servers", "s:" <> entryName entry, "s:" <> entryValue entry]

-- Whether the Kamailio of a slot learns of no other machine's instance of
-- the gateway that the mesh lists: DMQ asks only the notification addresses
-- that it started with, and a generation that started before the mesh
-- listed one, as when the gateway's instances deploy at once, has none of them.
lonely :: Context -> Slot -> IO Bool
lonely context of' = do
  gateway <- settings (directory context)
  remotes <- map canonical <$> remoteInstances context gateway
  if null remotes
    then pure False
    else do
      written <- maybe "" TE.decodeUtf8 <$> readOptionalFile (slotDirectory (at context) of' </> "instance.cfg")
      let notified = [canonical (T.takeWhile (/= ']') found) | found <- after "DMQ_REMOTE \"sip:[" written]
      if any (`elem` remotes) notified
        then pure False
        else do
          listed <- rpcAt (at context) of' ["dmq.list_nodes"]
          let known = [canonical (T.takeWhile (\character -> character `elem` ("0123456789abcdefABCDEF:." :: String)) (T.dropWhile (== '[') found)) | found <- after "host: " (output listed)]
          pure (succeeded listed && not (any (`elem` known) remotes))

-- The registrations that a generation knows.
contacts :: Context -> Slot -> IO Int
contacts context of' = length . after "AoR: " . output <$> rpcAt (at context) of' ["ul.dump"]

-- Starts a new generation in a free slot and makes it the current one, or
-- returns nothing when it does not start: the current one keeps going.
startGeneration :: Context -> [Generation] -> Text -> Health -> IO (Maybe Generation)
startGeneration context generations wanted known = do
  free <- freeSlots context (map slot generations)
  case free of
    [] -> pure Nothing
    to : _ -> do
      let paths' = at context
          current = case filter isCurrent generations of
            found : _ -> Just found
            [] -> Nothing
          previous = slot <$> current
      -- The client registrations that the current one has, on disk, where
      -- Kamailio writes them only when asked or when it stops.
      forM_ previous $ \from -> rpcAt paths' from ["db_text.dump"]
      prepareSlot context to previous
      launched <- launch context to
      case launched of
        Nothing -> pure Nothing
        Just process -> do
          when (isJust current) (promote context to False)
          time <- seconds
          let generation = Generation to process wanted time Current
          -- Before it takes calls, the registrations that the current one
          -- knows.
          forM_ previous $ \from -> do
            had <- contacts context from
            let wait :: Int -> IO ()
                wait left = do
                  has <- contacts context to
                  when (left > 0 && has < had) (threadDelay 500000 >> wait (left - 1))
            wait 20
          -- The health of applications' instances, which it takes calls by,
          -- and what the current one's checks found of trunks' servers: the
          -- new one checks them from now on.
          void (restoreHealth context known to)
          forM_ previous $ \from -> copyChecks context from to
          let everyone = generations ++ [generation]
          announce context everyone
          forM_ previous $ \from -> promote context from False
          -- It passes on what belongs to the others from when it takes
          -- their traffic.
          announceCurrent context [generation] to
          switched <- switchTo context to (liveSlots everyone)
          if switched
            then do
              when (isJust current) (promote context to True)
              announceCurrent context everyone to
              pure (Just generation)
            else do
              -- Back to what was, before the new one stops.
              forM_ previous $ \from -> do
                void (switchTo context from (liveSlots generations))
                promote context from True
              void (trySync (signalProcess sigTERM process))
              pure Nothing
