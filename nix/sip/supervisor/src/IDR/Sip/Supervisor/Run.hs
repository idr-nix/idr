-- Runs Kamailio and keeps its data current: on reload, every few seconds the
-- instances and trunk addresses, and the health of instances.
module IDR.Sip.Supervisor.Run
  ( run,
    reload,
    stopGateway,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_)
import Control.Monad (filterM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (logLine)
import IDR.Sip.Network (addresses, ownProgram)
import IDR.Sip.Stored (formatVersion)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Config
import IDR.Sip.Supervisor.Gateway
import IDR.Sip.Supervisor.Generations
import IDR.Sip.Supervisor.Lookup (holds)
import IDR.Sip.Supervisor.Render
import IDR.Sip.Supervisor.Rpc
import IDR.Sip.Supervisor.Status
import IDR.Sip.Types
import MAlonzo.Code.IDR.Sip.Foreign (decideSlot, drained)
import System.Directory (doesPathExist)
import System.Exit (exitFailure, exitSuccess)
import System.FilePath ((</>))
import System.Posix.Process (executeFile)

-- What reload asks for: the configuration's fingerprint, and the supervisor
-- that asks. Every version of the format has these two, by which a running
-- supervisor gives way to a newer one.
data Request = Request {configuration :: Text, supervisor :: FilePath}

instance FromJSON Request where
  parseJSON = withObject "request" $ \o -> Request <$> o .: "configuration" <*> o .: "supervisor"

instance ToJSON Request where
  toJSON asked = object ["version" .= formatVersion, "configuration" .= configuration asked, "supervisor" .= supervisor asked]

data State = State
  { generations :: [Generation],
    -- What the started Kamailio has, or older: a newer request applies.
    applied :: Text,
    -- The certificates that Kamailio has loaded, and how often in a row it
    -- could not load renewed ones.
    loaded :: Text,
    reloadFailures :: Int,
    rejectedTls :: Maybe Text,
    -- A configuration that did not start, which is tried again after five
    -- minutes, or once it changes.
    failed :: (Text, Integer),
    desired :: Text,
    started :: Integer,
    -- When a new generation loads the dialogs of those that drain, which
    -- no longer ping their calls: once the ACKs of calls that they
    -- answered just before have come, which fix those dialogs' timeouts.
    loadAt :: Maybe Integer,
    states :: Health,
    -- Whether the next check sets every state again: after a new
    -- generation or a reload of the instances, whose restore of the states
    -- stops at a generation that did not answer in time.
    refreshHealth :: Bool,
    pending :: [Text],
    tick :: Int,
    records' :: Kept,
    lonelyChecks :: Int,
    held :: [Text]
  }

currentOf :: [Generation] -> IO Generation
currentOf found = case filter isCurrent found of
  current : _ -> pure current
  [] -> fail "no Kamailio generation is current"

run :: FilePath -> IO ()
run from = do
  paths' <- paths
  self <- ownProgram
  gateway <- settings from
  net <- addresses (privateAddresses gateway)
  let context = Context paths' from net (privateAddresses gateway) (recovery gateway) (kamailioPorts gateway)
  adopted <- loadGenerations paths'
  -- Over generations that it adopts, a new supervisor loads every table and
  -- the certificates once.
  let fresh = null adopted
  applied' <- if fresh then fingerprint paths' from else pure ""
  loaded' <- if fresh || (null (certificates (tls gateway)) && Map.null (tlsClients (tls gateway)) && Map.null (tlsServers (tls gateway))) then certificatesHash paths' gateway else pure ""
  -- Room for the tables that a generation starts with, also after the gateway
  -- stopped on a full filesystem.
  kept <- keepFree paths' (records gateway)
  void (render paths' from net)
  running <-
    if any isCurrent adopted
      then pure adopted
      else do
        wanted <- kamailioConfig context
        -- Beside those that were found without a current one, which drain.
        first' <- startGeneration context adopted wanted Map.empty >>= maybe (fail "Kamailio did not start") pure
        saveGenerations paths' (adopted ++ [first'])
        pure (adopted ++ [first'])
  current <- currentOf running
  -- In this version's format from now on.
  saveGenerations paths' running
  -- A current generation that was found again has no known configuration:
  -- one with this configuration replaces it.
  wanted' <- if T.null (config current) then kamailioConfig context else pure (config current)
  -- The calls of a gateway that restarted.
  loadDialogs context (slot current)
  before <- recordsDeletedAt paths'
  let withReadiness = if recovery gateway then concurrently_ (recoveryHeartbeat paths' (gatewayId gateway)) else id
  withReadiness $
    loop
      context
      self
      State
        { generations = running,
          applied = applied',
          loaded = loaded',
          rejectedTls = Nothing,
          reloadFailures = 0,
          failed = ("", 0),
          desired = wanted',
          started = since current,
          loadAt = Nothing,
          states = Map.empty,
          refreshHealth = False,
          pending = if fresh then [] else allTables,
          tick = 0,
          records' = kept {deletedAt = Just (fromMaybe before (deletedAt kept))},
          lonelyChecks = 0,
          held = []
        }

loop :: Context -> FilePath -> State -> IO ()
loop context self state0 = do
  let paths' = at context
      from = directory context
  threadDelay 2000000
  gateway <- settings from
  when (kamailioPorts gateway /= first context) $ logLine "Kamailio's ports changed; it restarts" >> exitSuccess
  when (privateAddresses gateway /= privateBinds context) $ logLine "the SIP gateway's private addresses changed; it restarts" >> exitSuccess
  when (recovery gateway /= recovering context) $ logLine "the SIP gateway's recovery mode changed; it restarts" >> exitSuccess
  current <- currentOf (generations state0)
  running <- alive (pid current)
  unless running $ logLine "the current Kamailio exited" >> exitFailure
  -- A process that started before the gateway had leases sees none of them;
  -- the unit restarts with them.
  leases <- doesPathExist leasesDirectory
  when (not leases && not (Map.null (registrations gateway))) $ logLine "the gateway registers at providers but sees no leases; restarting" >> exitSuccess
  asked <- fromMaybe (Request (applied state0) self) <$> decoded (runtime paths' </> "requested")
  -- A new version of the supervisor takes over, and Kamailio goes on.
  when (supervisor asked /= self) $ do
    logLine "the supervisor changed; the new one takes over"
    saveGenerations paths' (generations state0)
    executeFile (supervisor asked) False ["run", from] Nothing
  let requested = configuration asked
  -- A new script or setting starts a new generation, which takes over from
  -- the current one; rtpengine and the calls' media stay. It waits while
  -- every slot is taken, until the oldest draining one has stopped.
  wanted <- if requested /= applied state0 then kamailioConfig context else pure (desired state0)
  -- The health of applications' instances, which a new generation starts
  -- with. Every minute, each generation takes every state again, also one
  -- that it could not take when it started or reloaded its instances.
  checked <- checkHealth context (states state0) (liveSlots (generations state0)) (tick state0 `mod` 30 == 0 || refreshHealth state0)
  served <- certificatesHash paths' gateway
  now' <- seconds
  let state1 = state0 {desired = wanted, states = checked, refreshHealth = False}
      candidate = wanted <> served
      retried = rejectedTls state1 /= Just candidate && (fst (failed state1) /= candidate || now' - snd (failed state1) >= 300)
      changed = wanted /= config current && retried
  -- A new generation learns of the gateway's other instances from the start,
  -- and takes their registrations: once two checks, 30 seconds apart, find
  -- the current one alone, as an instance that starts makes itself known.
  (alone, state2) <-
    if not changed && tick state1 `mod` 30 == 15 && retried
      then do
        found <- lonely context (slot current)
        let count = if found then lonelyChecks state1 + 1 else 0
        if count >= 2
          then do
            logLine ("the Kamailio in slot " ++ show (slot current) ++ " knows no other instance of the gateway that the mesh lists; a new one starts")
            pure (True, state1 {lonelyChecks = 0})
          else pure (False, state1 {lonelyChecks = count})
      else pure (False, state1)
  -- Renewed certificates, in the files that Kamailio reads. A reload that
  -- fails, as when connections keep older ones in memory, is tried again;
  -- the third failure starts a new generation, unless the certificates are
  -- broken, which Kamailio would not start with.
  (renewed, state3) <-
    if retried && wanted == config current && not alone && served /= loaded state2
      then do
        reloaded <- succeeded <$> rpc paths' ["tls.reload"]
        if reloaded
          then pure (False, state2 {loaded = served, reloadFailures = 0})
          else do
            let failures = reloadFailures state2 + 1
            logLine ("Kamailio could not load the renewed certificates (" ++ show failures ++ " times)")
            pure (failures >= 3, state2 {reloadFailures = failures})
      else pure (False, state2)
  let wantsSlot = changed || alone || renewed
  valid <- if wantsSlot && (changed || served /= loaded state3) then certificatesValid paths' gateway else pure True
  unless valid $ logLine "the renewed TLS credentials are not valid; the gateway keeps the loaded ones"
  let replace = wantsSlot && valid
      checkedTls = if valid then state3 else state3 {rejectedTls = Just candidate, reloadFailures = 0}
  state4 <- case loadAt checkedTls of
    Just due | now' >= due -> loadDialogs context (slot current) >> pure checkedTls {loadAt = Nothing}
    _ -> pure checkedTls
  -- One that has not exited half a minute after it was told to stop is
  -- ended, so that its slot is free and the next one can stop.
  forM_ (generations state4) $ \generation -> case phase generation of
    Stopping since' | now' - since' >= 30 -> do
      lasting <- alive (pid generation)
      when lasting $ do
        logLine ("the Kamailio in slot " ++ show (slot generation) ++ " did not stop and is ended")
        endKamailio (pid generation)
    _ -> pure ()
  -- Generations that have exited free their slots.
  remaining <- filterM (\generation -> if isCurrent generation then pure True else alive (pid generation)) (generations state4)
  when (length remaining /= length (generations state4)) $ do
    saveGenerations paths' remaining
    announce context remaining
    void (switchTo context (slot current) (liveSlots remaining))
    loadDialogs context (slot current)
  -- Only a generation that is wanted looks for a slot.
  free <- if replace then freeSlots context (map slot remaining) else pure []
  state5 <- case decideSlot replace (not (null free)) (any isStopping remaining) (any isDraining remaining) of
    -- With every slot taken, the oldest draining generation stops, and the
    -- new one waits for its slot.
    StopOldest -> case sortOn since (filter isDraining remaining) of
      oldest : _ -> do
        stopped <- stop context remaining [slot oldest] (slot current)
        pure state4 {generations = stopped}
      [] -> pure state4 {generations = remaining}
    Start -> do
      next <- startGeneration context remaining wanted (states state4)
      case next of
        Nothing -> do
          logLine "a new Kamailio did not start; the current one goes on"
          pure state4 {generations = remaining, failed = (candidate, now')}
        Just new -> do
          -- It drains from now on.
          switched <- seconds
          let everyone = [if isCurrent generation then generation {phase = Draining, since = switched} else generation | generation <- remaining] ++ [new]
          saveGenerations paths' everyone
          pure state4 {generations = everyone, loaded = served, rejectedTls = Nothing, reloadFailures = 0, started = since new, loadAt = Just (since new + 10), refreshHealth = True}
    _ -> pure state4 {generations = remaining}
  serving <- currentOf (generations state5)
  -- Leases taken or lost apply at once.
  holding <- filterM holds (Map.keys (registrations gateway))
  state6 <-
    if requested /= applied state5 || tick state5 `mod` 5 == 0 || not (null (pending state5)) || holding /= held state5
      then do
        rendered <- render paths' from (network context)
        let tables = pending state5 ++ rendered
            instances' = "dispatcher.list" `elem` tables
        refused <- apply paths' (slot serving) tables
        -- The current one's instances take calls again first: the reload
        -- left those with an HTTP check inactive. Those that drain get
        -- every known state, also those that the current one did not take.
        restored <- if instances' then restoreHealth context (states state5) (slot serving) else pure (states state5)
        -- Those that drain take the same data, but no registrations.
        forM_ (filter isDraining (generations state5)) $ \generation -> do
          void (apply paths' (slot generation) (filter (/= "uacreg") tables))
          when instances' $ void (restoreHealth context (states state5) (slot generation))
        pure state5 {held = holding, pending = refused, states = restored, refreshHealth = refreshHealth state5 || instances', applied = requested}
      else pure state5
  -- A generation that drains stops once it has no public connections and
  -- no transactions, not before its transactions of the switch end, or
  -- after the gateway's drain limit. Its slot is free once it has exited.
  state7 <-
    if tick state6 `mod` 5 == 0 && any isDraining (generations state6)
      then do
        done <- flip filterM (filter isDraining (generations state6)) $ \generation -> do
          let age = now' - since generation
          connections <- publicConnections context (slot generation)
          -- Without public connections it takes no calls, and its probes
          -- of applications' instances end, which would keep transactions
          -- open.
          when (connections == Just 0) $ void (rpcAt paths' (slot generation) ["dispatcher.ping_active", "0"])
          let settled = age >= 35
              quiet = connections == Just 0
          -- Asked only of one that could have drained: each answer may take
          -- its time.
          still <- if settled && quiet then (== Just 0) . (`rpcValue` "current") <$> rpcAt paths' (slot generation) ["tm.stats"] else pure False
          pure (drained settled quiet still (maybe False (age >=) (drainLimit gateway)))
        if null done
          then pure state6
          else do
            logLine ("the Kamailio in slots " ++ T.unpack (T.intercalate ", " (map (T.pack . show . slot) done)) ++ " has drained")
            stopped <- stop context (generations state6) (map slot done) (slot serving)
            pure state6 {generations = stopped}
      else pure state6
  -- Room for records, every 30 seconds.
  state8 <-
    if tick state7 `mod` 15 == 0
      then do
        kept <- keepFree paths' (records gateway)
        let had = records' state7
        pure state7 {records' = kept {deleted = deleted had + deleted kept, deletedAt = if isJust (deletedAt kept) then deletedAt kept else deletedAt had}}
      else pure state7
  when (tick state8 `mod` 5 == 0) $ do
    promote context (slot serving) True
    forM_ (filter isDraining (generations state8)) $ \generation -> promote context (slot generation) False
    writeStatus context (states state8) (started state8) (generations state8) (records' state8)
  loop context self state8 {tick = tick state8 + 1}

-- Asks run to apply the configuration, and to give way if this is a new
-- version of the supervisor.
reload :: FilePath -> IO ()
reload from = do
  paths' <- paths
  self <- ownProgram
  wanted <- fingerprint paths' from
  save (runtime paths' </> "requested") (Request wanted self)

-- Before the gateway stops: ends the registrations that this instance made, so
-- that providers stop sending calls to it.
stopGateway :: IO ()
stopGateway = do
  paths' <- paths
  unregister paths' Map.empty []
