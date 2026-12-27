-- Runs the gateway: starts a generation for a new configuration, signals
-- renewed files, applies the user database, and stops generations that
-- have drained; answers reloads with what came of them.
module IDR.Coturn.Supervisor.Run
  ( run,
    reload,
    stopGateway,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, join, unless, when)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (sortOn)
import Data.Maybe (catMaybes, fromMaybe, isNothing, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, removeIfExists, write)
import IDR.Common.Log (logLine, trySync)
import IDR.Coturn.Supervisor.Base
import IDR.Coturn.Supervisor.Database (applyScript, script)
import IDR.Coturn.Supervisor.Generations
import IDR.Coturn.Supervisor.Metrics
import IDR.Coturn.Supervisor.Network
import IDR.Coturn.Supervisor.Render
import IDR.Coturn.Supervisor.Settings
import IDR.Coturn.Types
import IDR.Sip.Stored (cached, store)
import MAlonzo.Code.IDR.Coturn.Foreign (decideChange, decideSlot, drained, retry)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitWith)
import System.FilePath ((</>))
import System.Posix.Process (executeFile, getProcessID)
import System.Posix.Signals (sigKILL, sigTERM, sigUSR2, signalProcess)
import System.Posix.Types (ProcessID)
import Text.Read (readMaybe)

-- What reload asks for, and the supervisor that asks: a running supervisor
-- gives way to a newer one.
data Request = Request {requestId :: Integer, supervisor :: FilePath}

instance FromJSON Request where
  parseJSON = withObject "request" $ \o -> Request <$> o .: "id" <*> o .: "supervisor"

instance ToJSON Request where
  toJSON asked = object ["id" .= requestId asked, "supervisor" .= supervisor asked]

-- What came of a request: applied, or why not.
data Answer = Answer {answerId :: Integer, applied :: Bool, message :: Text}

instance FromJSON Answer where
  parseJSON = withObject "answer" $ \o -> Answer <$> o .: "id" <*> o .: "applied" <*> o .: "message"

instance ToJSON Answer where
  toJSON answer = object ["id" .= answerId answer, "applied" .= applied answer, "message" .= message answer]

data State = State
  { generations :: [Generation],
    addresses :: Addresses,
    -- The files that the running generations have read.
    filesSeen :: Text,
    -- The script that the database has, and since when.
    databaseApplied :: Maybe (Text, Integer),
    -- A configuration that did not start, and when.
    failed :: Maybe (Text, Integer),
    answered :: Integer,
    -- What went wrong with the last new generation.
    problem :: Maybe String,
    -- A database script that did not apply, when, and why: tried again on
    -- request, when it changes, or after five minutes.
    databaseFailure :: Maybe (Text, Integer, String),
    -- What keeps the gateway from its configuration now, for the status, the
    -- metrics and the answer to a reload.
    reported :: Maybe String,
    forcedStops :: Integer,
    startFailures :: Integer,
    -- What each generation's exporter showed last.
    scrapes :: [(Slot, Maybe Text)],
    tick :: Int
  }

currentOf :: [Generation] -> Maybe Generation
currentOf = listToMaybe . filter isCurrent

run :: FilePath -> IO ()
run from = do
  paths' <- paths
  self <- ownProgram
  gateway <- settings from
  exporter' <- newExporter
  let context = Context paths' from exporter'
  found <- waitForAddresses gateway
  adopted <- loadGenerations context gateway
  -- A turnserver that the list does not name, as one whose supervisor ended
  -- while it started, would share its slot's ports with the next one there.
  strays <- filter (`notElem` map pid adopted) <$> ownTurnservers
  forM_ strays $ \process -> logLine ("the turnserver " ++ show process ++ " belongs to no generation and is ended") >> trySync (signalProcess sigKILL process)
  -- The switch may be behind the list, when the supervisor before this one
  -- ended between the two.
  forM_ (currentOf adopted) $ \current -> switchTo paths' (slot current) (liveSlots adopted)
  -- The database before the first generation, which authenticates with it.
  -- Generations that run on keep the one that they have, and the loop tries
  -- again.
  database' <- applyDeclared paths' gateway Nothing
  case database' of
    Left problem'
      | any isCurrent adopted -> logLine problem'
      | otherwise -> fail problem'
    Right _ -> pure ()
  files' <- filesFingerprint paths' gateway
  generations' <-
    if any isCurrent adopted
      then pure adopted
      else do
        -- Beside those that were found without a current one, which drain.
        wanted <- fingerprint paths' gateway found >>= either fail pure
        started' <- startGeneration context gateway found adopted wanted
        case started' of
          Left problem' -> logLine problem' >> exitFailure
          Right everyone -> pure everyone
  saveGenerations paths' generations'
  now' <- seconds
  given <- cached (runtime paths' </> "answer.json")
  loop
    context
    self
    State
      { generations = generations',
        addresses = found,
        -- Generations that it found again read the files again: they may
        -- have changed while no supervisor ran.
        filesSeen = if null adopted then files' else "",
        databaseApplied = either (const Nothing) (fmap (\sha -> (sha, now'))) database',
        failed = Nothing,
        -- An answered request may name an older supervisor than this one.
        -- One without an answer gets it once the loop has looked at it.
        answered = maybe 0 answerId given,
        problem = Nothing,
        databaseFailure = Nothing,
        reported = Nothing,
        forcedStops = 0,
        startFailures = 0,
        scrapes = [],
        tick = 0
      }

-- Applies the declared database when its script differs from the applied
-- one; returns the applied script's fingerprint, if any.
applyDeclared :: Paths -> Gateway -> Maybe Text -> IO (Either String (Maybe Text))
applyDeclared paths' gateway applied' = case database gateway of
  Nothing -> pure (Right Nothing)
  Just declared -> do
    written <- script paths' gateway declared
    case written of
      Left problem' -> pure (Left problem')
      Right text -> do
        let sha = sha256 (TE.encodeUtf8 text)
        if Just sha == applied'
          then pure (Right (Just sha))
          else fmap (const (Just sha)) <$> applyScript gateway text

-- Slots without a generation whose ports, from the gateway's first port now,
-- are none of a generation that started from another one.
freeSlots :: Gateway -> [Generation] -> [Slot]
freeSlots gateway generations' =
  [ to
  | to <- slotsOf gateway,
    to `notElem` map slot generations',
    all (\generation -> abs (slotPort (slotPorts gateway) to Listening - slotPort (portBase generation) (slot generation) Listening) >= 8) generations'
  ]

-- Starts a new current generation in a free slot, and makes it take new
-- flows; the one that was current drains from then on.
startGeneration :: Context -> Gateway -> Addresses -> [Generation] -> Text -> IO (Either String [Generation])
startGeneration context gateway found generations' wanted = do
  case freeSlots gateway generations' of
    [] -> pure (Left "no slot is free for a new coturn generation")
    to : _ -> do
      text <- render (at context) gateway found to
      case text of
        Left problem' -> pure (Left problem')
        Right text' -> do
          launched <- launch context gateway found to text'
          case launched of
            Left problem' -> pure (Left problem')
            Right new -> do
              now' <- seconds
              let generation = new {config = wanted, since = now'}
                  everyone = [if isCurrent old then old {phase = Draining, since = now', emptyLooks = 0} else old | old <- generations'] ++ [generation]
              -- Recorded before it takes traffic: a supervisor that starts in
              -- between knows it, and asks the switch again.
              saveGenerations (at context) everyone
              switched <- switchTo (at context) to (liveSlots everyone)
              if switched
                then do
                  logLine ("coturn generation in slot " ++ show to ++ " is current")
                  pure (Right everyone)
                else do
                  kill generation
                  -- Back to what was.
                  saveGenerations (at context) generations'
                  forM_ (currentOf generations') $ \old -> switchTo (at context) (slot old) (liveSlots generations')
                  pure (Left "the switch did not send new flows to the new generation")

loop :: Context -> FilePath -> State -> IO ()
loop context self state0 = do
  threadDelay 1000000
  let paths' = at context
  gateway <- settings (from context)
  request <- cached (runtime paths' </> "requested")
  let asked = maybe False ((> answered state0) . requestId) request
  -- A new version of the supervisor takes over; the generations go on.
  forM_ request $ \found -> when (asked && supervisor found /= self) $ do
    logLine "the supervisor changed; the new one takes over"
    saveGenerations paths' (generations state0)
    executeFile (supervisor found) False ["run", from context] Nothing
  now' <- seconds
  -- A reload may introduce private addresses that the previous gateway never
  -- checked. Otherwise poll occasionally for changes, as of a public IP.
  looked <- if asked || tick state0 `mod` 5 == 0 then lookAround gateway else pure Nothing
  let addresses' = fromMaybe (addresses state0) looked
  -- Generations that have exited free their slots, and their flows end.
  remaining <- filterM running (generations state0)
  let exited = filter (`notElem` map slot remaining) (map slot (generations state0))
  unless (null exited) $ do
    logLine ("the coturn generations in slots " ++ unwords (map show exited) ++ " have exited")
    saveGenerations paths' remaining
    forM_ (currentOf remaining) $ \current -> switchTo paths' (slot current) (liveSlots remaining)
  -- One that has not exited half a minute after it was told to stop ends.
  forM_ remaining $ \generation -> case phase generation of
    Stopping since' | now' - since' >= 30 -> logLine ("the coturn generation in slot " ++ show (slot generation) ++ " did not stop and is ended") >> kill generation
    _ -> pure ()
  wanted <- fingerprint paths' gateway addresses'
  files' <- filesFingerprint paths' gateway
  databaseScript <- maybe (pure (Right Nothing)) (fmap (fmap (Just . sha256 . TE.encodeUtf8)) . script paths' gateway) (database gateway)
  let current = currentOf remaining
      changed = case wanted of
        Right fingerprint' -> maybe True ((/= fingerprint') . config) current
        Left _ -> False
      -- A configuration that failed again only on request, when it changes,
      -- or after five minutes.
      retried = case (wanted, failed state0) of
        (Right fingerprint', Just (failing, at')) -> retry asked (fingerprint' /= failing) (now' - at' >= 300)
        _ -> True
      databaseChanged = case databaseScript of
        Right (Just sha) -> Just sha /= fmap fst (databaseApplied state0) && maybe True (\(failing, at', _) -> asked || failing /= sha || now' - at' >= 300) (databaseFailure state0)
        _ -> False
  -- The database first: a new generation authenticates with it.
  (databaseApplied', databaseFailure') <-
    if databaseChanged
      then do
        result <- applyDeclared paths' gateway (fmap fst (databaseApplied state0))
        case (result, databaseScript) of
          (Right sha, _) -> logLine "the user database is applied" >> pure (fmap (\found -> (found, now')) sha, Nothing)
          (Left problem', Right (Just sha)) -> logLine problem' >> pure (databaseApplied state0, Just (sha, now', problem'))
          (Left problem', _) -> logLine problem' >> pure (databaseApplied state0, databaseFailure state0)
      else pure (databaseApplied state0, databaseFailure state0)
  let databaseProblem = case databaseScript of
        Left problem' -> Just problem'
        Right (Just sha)
          | Just sha /= fmap fst databaseApplied',
            Just (failing, _, problem') <- databaseFailure',
            failing == sha ->
              Just problem'
        _ -> Nothing
      -- A new generation only with the database that it needs; the current
      -- one goes on meanwhile.
      Actions newGeneration' signal' _ = decideChange (isNothing current || (changed && retried && isNothing databaseProblem)) (files' /= filesSeen state0) databaseChanged
  -- Renewed files reach every generation, also those that drain.
  when signal' $ do
    logLine "files that coturn reads changed: its generations read them again"
    signalAll sigUSR2 (filter (not . isStopping) remaining)
  let free = freeSlots gateway remaining
      state1 = state0 {generations = remaining, addresses = addresses', filesSeen = files', databaseApplied = databaseApplied', databaseFailure = databaseFailure'}
  -- A new generation, in a free slot; with every slot taken, the oldest
  -- that drains stops, and the new one waits for its slot.
  -- When no slot would be free even beside the current generation alone,
  -- nothing that drains is stopped for it: the reload fails at once.
  let hopeless = newGeneration' && any isCurrent remaining && null (freeSlots gateway (filter isCurrent remaining))
  (state2, pending) <- case (if hopeless then Hold else decideSlot newGeneration' (not (null free)) (any isStopping remaining) (any isDraining remaining)) of
    Start -> case wanted of
      Left problem' -> do
        when asked (logLine problem')
        pure (state1 {problem = Just problem'}, False)
      Right fingerprint' -> do
        started' <- startGeneration context gateway addresses' remaining fingerprint'
        case started' of
          Right everyone -> pure (state1 {generations = everyone, failed = Nothing, problem = Nothing}, False)
          Left problem' -> do
            logLine (problem' ++ "; the current generation goes on")
            pure (state1 {failed = Just (fingerprint', now'), problem = Just problem', startFailures = startFailures state1 + 1}, False)
    StopOldest -> case sortOn since (filter isDraining remaining) of
      oldest : _ -> do
        logLine ("every slot is taken: the oldest coturn generation, in slot " ++ show (slot oldest) ++ ", stops with its allocations")
        stopped <- stopGenerations paths' remaining [slot oldest]
        pure (state1 {generations = stopped, forcedStops = forcedStops state1 + 1}, True)
      [] -> pure (state1, True)
    -- Waiting is only for a slot that a stopping generation frees: when the
    -- ports at the gateway's first port overlap those of running generations,
    -- the reload fails at once, with the reason.
    Hold
      | any isStopping remaining && not hopeless -> pure (state1, True)
      | otherwise -> pure (state1 {problem = Just "no slot is free: the ports from slotPorts.from overlap those of running generations"}, False)
    Idle -> pure (state1 {problem = if changed && not retried then problem state1 else Nothing}, False)
  -- Generations that drain stop once they have no allocations, at two looks
  -- five seconds apart, or after the gateway's limit.
  (state3, scraped) <-
    if tick state2 `mod` 5 == 0
      then do
        looks <- forM (generations state2) $ \generation -> do
          text <- scrape (exporter context) (slotPort (portBase generation) (slot generation) Prometheus) (prometheusPath gateway)
          pure (generation, text)
        let updated =
              [ if isDraining generation
                  then generation {emptyLooks = if (text >>= allocations) == Just 0 then emptyLooks generation + 1 else 0}
                  else generation
              | (generation, text) <- looks
              ]
            done =
              [ slot generation
              | generation <- updated,
                isDraining generation,
                drained (now' - since generation >= 5) (emptyLooks generation >= 2) (maybe False (now' - since generation >=) (drainLimit gateway))
              ]
        stopped <-
          if null done
            then saveGenerations paths' updated >> pure updated
            else do
              logLine ("the coturn generations in slots " ++ unwords (map show done) ++ " have drained")
              stopGenerations paths' updated done
        pure (state2 {generations = stopped, scrapes = [(slot generation, text) | (generation, text) <- looks]}, True)
      else pure (state2, False)
  -- The status at every pass, so that it shows a new generation before a
  -- reload returns; the metrics with each look.
  -- A configuration that cannot be written out counts too, also while the
  -- current generation goes on with the one before.
  let reported' = listToMaybe (catMaybes [problem state3, databaseProblem, either Just (const Nothing) wanted])
      state3' = state3 {reported = reported'}
      looks = [(generation, join (lookup (slot generation) (scrapes state3))) | generation <- generations state3]
  writeStatus paths' gateway state3' now' looks
  when scraped $ writeMetrics gateway state3' now' looks
  when (tick state3 `mod` 30 == 0) $ collectSecrets paths' gateway (generations state3)
  -- The answer, once nothing waits for a slot.
  state4 <-
    case request of
      Just found | asked && not pending -> do
        store (runtime paths' </> "answer.json") (Answer (requestId found) (isNothing reported') (maybe "applied" T.pack reported'))
        pure state3' {answered = requestId found}
      _ -> pure state3'
  loop context self state4 {tick = tick state4 + 1}

-- Tells generations to stop; the switch sends their flows nowhere new, and
-- their slots are free once they have exited.
stopGenerations :: Paths -> [Generation] -> [Slot] -> IO [Generation]
stopGenerations paths' generations' stopped = do
  time <- seconds
  let updated = [if slot generation `elem` stopped then generation {phase = Stopping time} else generation | generation <- generations']
  saveGenerations paths' updated
  forM_ (currentOf updated) $ \current -> switchTo paths' (slot current) (liveSlots updated)
  forM_ (filter ((`elem` stopped) . slot) updated) terminate
  pure updated

-- Secrets that neither the settings nor a running generation name.
collectSecrets :: Paths -> Gateway -> [Generation] -> IO ()
collectSecrets paths' gateway generations' = do
  present <- filter (not . T.isPrefixOf "." . T.pack) <$> listIfPresent (secretsDirectory paths')
  configurations <- forM generations' $ \generation -> either (const "") id <$> trySync (BS.readFile (slotDirectory paths' (slot generation) </> "turnserver.conf"))
  let named = map T.unpack (secretNames gateway ++ maybe [] databaseSecretNames (database gateway))
      used name = name `elem` named || any (BS.isInfixOf (BC.pack (secretsDirectory paths' </> name))) configurations
  forM_ (filter (not . used) present) $ \name -> removeIfExists (secretsDirectory paths' </> name)
  where
    databaseSecretNames declared = map realmSecret (secrets declared) ++ map userSecret (users declared) ++ map keySecret (oauthKeys declared)

stateName :: Generation -> Text
stateName generation = case phase generation of
  Current -> "current"
  Draining -> "draining"
  Stopping _ -> "stopping"

writeStatus :: Paths -> Gateway -> State -> Integer -> [(Generation, Maybe Text)] -> IO ()
writeStatus paths' _ state' now' looks =
  store
    (runtime paths' </> "status.json")
    ( object
        [ "time" .= now',
          "generations"
            .= [ object
                   [ "slot" .= slot generation,
                     "pid" .= toInteger (pid generation),
                     "state" .= stateName generation,
                     "since" .= since generation,
                     "allocations" .= (text >>= allocations)
                   ]
               | (generation, text) <- looks
               ],
          "addresses" .= addresses state',
          "database" .= fmap (\(sha, at') -> object ["fingerprint" .= sha, "applied" .= at']) (databaseApplied state'),
          "forcedStops" .= forcedStops state',
          "startFailures" .= startFailures state',
          "problem" .= fmap T.pack (reported state')
        ]
    )

writeMetrics :: Gateway -> State -> Integer -> [(Generation, Maybe Text)] -> IO ()
writeMetrics gateway state' now' looks = do
  let gatewayLabel = ("gateway", unit gateway)
      theirs = [map (fmap (labelled [gatewayLabel, ("slot", T.pack (show (slot generation))), ("state", stateName generation)])) (families text) | (generation, Just text) <- looks]
      count state'' = length [() | (generation, _) <- looks, stateName generation == state'']
      oldest = case [now' - since generation | (generation, _) <- looks, isDraining generation] of
        [] -> 0
        ages -> maximum ages
      -- Every sample names the gateway, as two gateways of a machine write the
      -- same metrics.
      sample name labels value = name <> "{" <> T.intercalate "," [key <> "=\"" <> label <> "\"" | (key, label) <- gatewayLabel : labels] <> "} " <> T.pack (show value)
      gauge name help values = ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " gauge"] ++ [sample name labels value | (labels, value) <- values]
      counter name help value = ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " counter", sample name [] value]
      own =
        T.unlines $
          gauge "idr_coturn_generations" "coturn generations by state." [([("state", state'')], toInteger (count state'')) | state'' <- ["current", "draining", "stopping"]]
            ++ gauge "idr_coturn_slots_free" "Slots without a generation." [([], toInteger (slotCount gateway - length looks))]
            ++ gauge "idr_coturn_oldest_drain_seconds" "Seconds for which the oldest draining generation has drained." [([], oldest)]
            ++ gauge "idr_coturn_database_applied_timestamp_seconds" "When the user database was last applied." [([], maybe 0 snd (databaseApplied state'))]
            ++ gauge "idr_coturn_problem" "Whether the last change could not be applied." [([], if isNothing (reported state') then 0 else 1 :: Integer)]
            ++ gauge "idr_coturn_status_timestamp_seconds" "When this file was written." [([], now')]
            ++ counter "idr_coturn_forced_stops_total" "Draining generations stopped for want of a slot." (forcedStops state')
            ++ counter "idr_coturn_start_failures_total" "New generations that did not start." (startFailures state')
  target <- privateFile (metricsFile gateway)
  write Atomic (Just 0o644) target (TE.encodeUtf8 (own <> renderFamilies theirs))

-- Asks run to apply the configuration, and waits for what came of it: a
-- new generation that serves, the database, or why not.
reload :: FilePath -> IO ()
reload _ = do
  paths' <- paths
  self <- ownProgram
  id' <- microseconds
  store (runtime paths' </> "requested") (Request id' self)
  let wait :: Int -> IO ()
      wait 0 = logLine "the gateway did not answer the reload" >> exitFailure
      wait left = do
        answer <- cached (runtime paths' </> "answer.json")
        case answer of
          Just found | answerId found >= id' -> do
            if applied found
              then logLine "the gateway applied the configuration"
              else logLine ("the gateway did not apply the configuration: " ++ T.unpack (message found)) >> exitWith (ExitFailure 1)
          _ -> threadDelay 250000 >> wait (left - 1)
  wait 440

-- Before the gateway stops: every turnserver of the service ends. When the
-- supervisor has exited by itself, the generations stay for the one that
-- the service manager starts again.
stopGateway :: IO ()
stopGateway = do
  main' <- lookupEnv "MAINPID"
  case main' >>= readMaybe of
    Nothing -> logLine "the supervisor has exited: its coturn generations go on for the next one"
    Just running' -> do
      -- It would start a new turnserver in place of those that end.
      _ <- trySync (signalProcess sigTERM running')
      ours <- ownTurnservers
      forM_ ours $ \process -> trySync (signalProcess sigTERM process)
      let wait :: Int -> IO ()
          wait left = do
            still <- ownTurnservers
            unless (null still) $
              if left <= 0
                then forM_ still (trySync . signalProcess sigKILL)
                else threadDelay 250000 >> wait (left - 1)
      wait 40

-- The turnserver processes of this service, by its control group.
ownTurnservers :: IO [ProcessID]
ownTurnservers = do
  self <- getProcessID
  membership <- BS.readFile "/proc/self/cgroup"
  let group = BC.unpack (BC.takeWhileEnd (/= ':') (head' (BC.lines membership)))
  listed <- either (const "") id <$> trySync (BS.readFile ("/sys/fs/cgroup" ++ group ++ "/cgroup.procs"))
  let processes = [fromInteger number | Just (number, _) <- map BC.readInteger (BC.lines listed), fromInteger number /= self]
  filterM isTurnserver processes
  where
    head' found = case found of
      first : _ -> first
      [] -> ""
    isTurnserver process = do
      name <- trySync (BS.readFile ("/proc" </> show process </> "comm"))
      pure (either (const False) ((== "turnserver") . BC.strip) name)
