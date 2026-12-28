{-# LANGUAGE NoFieldSelectors #-}

-- The DHT supplies destinations to challenge. Nothing read here can
-- admit a peer, renew a grant or mark a path as working.
module IDR.Connectivity.Dht
  ( Discovery,
    new,
    run,
    reload,
    networkChanged,
    Report (..),
    reconcile,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently_, race_)
import Control.Concurrent.STM
import Control.Monad (forever, guard, when)
import Data.Aeson (Value (Null), object, (.=))
import Data.ByteString (ByteString)
import Data.IP (IP)
import Data.IntMap.Strict qualified as IM
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as Text
import IDR.Common.Log (trySync)
import IDR.Connectivity.Check qualified as Check
import IDR.Connectivity.Dht.Network qualified as Network
import IDR.Connectivity.Dht.Record qualified as R
import IDR.Connectivity.Diagnostics qualified as D
import IDR.Connectivity.Local (unknownNetwork)
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import System.Random (randomRIO)
import System.Timeout (timeout)

type Roots = Map Text [ByteString]

-- There is one writer per mutable key. The listener writes once for
-- the whole group. Each caller writes under its own name.
type Remote = (Text, Maybe Text)

data Interest = Interest
  { local :: Advert,
    families :: Set Bool,
    waiting :: Map Text Double,
    reached :: Set Remote
  }
  deriving (Eq)

data Hint = Hint
  { advert :: Advert,
    serial :: Integer,
    expires :: Double,
    since :: Double,
    nextProbe :: Double
  }

data State = State
  { config :: DhtConfig,
    history :: D.History,
    expected :: Map Text Int,
    generation :: TVar (Int, Roots),
    interest :: TVar (Maybe Interest),
    hints :: TVar (Map Remote Hint),
    published :: TVar (Maybe Double),
    lookedUp :: TVar (Maybe Double)
  }

type Discovery = Maybe State

data Report = Report
  { probes :: [(Text, Advert)],
    waiting :: [Advert],
    explore :: [Advert],
    status :: Value,
    diagnostics :: [D.Entry]
  }

roots :: DhtConfig -> Check.Credentials -> Roots
roots cfg credentials = M.fromSet (Check.dhtSecrets credentials) (M.keysSet cfg.callers <> M.keysSet cfg.listeners)

new :: Config -> Check.Credentials -> D.History -> IO Discovery
new cfg keys history = traverse setup cfg.dht
  where
    setup config = do
      let expected = (1 <$ config.callers) <> M.map length config.listeners
      State config history expected <$> newTVarIO (0, roots config keys) <*> newTVarIO Nothing <*> newTVarIO M.empty <*> newTVarIO Nothing <*> newTVarIO Nothing

reload :: Discovery -> Check.Credentials -> STM ()
reload Nothing _ = pure ()
reload (Just s) keys = do
  (epoch, prior) <- readTVar s.generation
  let current = roots s.config keys
  when (prior /= current) $ do
    writeTVar s.generation (epoch + 1, current)
    modifyTVar' s.hints (M.filterWithKey (\(name, _) _ -> M.lookup name prior == M.lookup name current))

networkChanged :: Discovery -> STM ()
networkChanged Nothing = pure ()
networkChanged (Just s) = do
  -- A new worker can start before the engine finishes the uplink scan.
  writeTVar s.interest Nothing
  modifyTVar' s.generation (\(n, keys) -> (n + 1, keys))

-- The engine never waits for DNS or a DHT traversal. Once all callers
-- are accounted for, there is no periodic publication or lookup.
reconcile :: Discovery -> Double -> Advert -> [IP] -> Map Text (Set Identity) -> STM Report
reconcile Nothing _ _ _ _ = pure (Report [] [] [] Null [])
reconcile (Just s) now local ips ready = do
  previous <- readTVar s.interest
  hints <- readTVar s.hints
  pub <- readTVar s.published
  fetch <- readTVar s.lookedUp
  let connected name = M.findWithDefault S.empty name ready
      missing = M.filterWithKey (\name count -> S.size (connected name) < count) s.expected
      waiting = M.mapWithKey (\name _ -> fromMaybe now (previous >>= M.lookup name . (.waiting))) missing
      reached = M.keysSet (M.filterWithKey (\(name, _) h -> S.member h.advert.identity (connected name)) hints)
      desired = Interest local (S.fromList (map isV6 ips)) waiting reached
      pending = M.filterWithKey (\k@(name, _) h -> M.member name waiting && S.notMember k reached && now < h.expires) hints
      due = M.filter (\h -> now >= h.nextProbe) pending
      probes = [(name, h.advert) | ((name, _), h) <- M.toList due]
      delayed = [(h.advert, max h.since (waiting M.! name)) | ((name, _), h) <- M.toList pending]
      stalled = [ad | (ad, since) <- delayed, now - since >= 5]
      alternatives = [ad | (ad, since) <- delayed, tryMapping now since]
      status =
        object
          [ "searching" .= M.size waiting,
            "candidates" .= M.size pending,
            "lastPublishBootSeconds" .= pub,
            "lastLookupBootSeconds" .= fetch
          ]
  when (previous /= Just desired) (writeTVar s.interest (Just desired))
  when (not (M.null due)) $ writeTVar s.hints (M.map (\h -> h {nextProbe = now + 3}) due <> hints)
  let detail
        | M.null waiting = "idle, no outstanding introductions"
        | null ips = "waiting for an uplink"
        | otherwise = Text.pack (show (M.size waiting)) <> " groups searching, " <> Text.pack (show (M.size pending)) <> " records to check"
  pure (Report probes stalled alternatives status [D.note "DHT" detail])

data Action = Publish | Lookup Remote

data Job = Job {name :: Text, action :: Action, slot :: R.Slot}

jobs :: DhtConfig -> Roots -> [Job]
jobs cfg keys = do
  (name, secrets) <- M.toList keys
  let (ours, theirs) = case M.lookup name cfg.callers of
        Just client -> (Just client, [Nothing])
        Nothing -> (Nothing, map Just (cfg.listeners M.! name))
  -- Include the retained key before looking up the first caller.
  [Job name Publish (R.slot secret ours) | secret <- secrets]
    ++ [Job name (Lookup (name, client)) (R.slot secret client) | client <- theirs, secret <- secrets]

data Schedule = Schedule {attempted :: Double, due :: Double, misses :: Int, sent :: Maybe Advert}

type Queue = Map (Double, Int) Job

publishing :: Job -> Bool
publishing job = case job.action of Publish -> True; Lookup _ -> False

-- An address change or renewal must not wait behind every missing caller.
-- Alternate when both queues are overdue so that neither can starve.
nextJob :: Double -> Bool -> (Queue, Queue) -> Maybe ((Double, Int), Job)
nextJob now preferWrite (writes, reads') = case (M.lookupMin writes, M.lookupMin reads') of
  (Nothing, readJob) -> readJob
  (write, Nothing) -> write
  (Just w@((a, _), _), Just r@((b, _), _))
    | a <= now && b <= now -> Just (if preferWrite then w else r)
    | otherwise -> Just (if a <= b then w else r)

run :: Config -> T.Telemetry -> Discovery -> IO ()
run _ _ Nothing = pure ()
run cfg metrics (Just s) = forever $ do
  (epoch, keys) <- readTVarIO s.generation
  let changed = fst <$> readTVar s.generation >>= check . (/= epoch)
      tasks = zip [0 :: Int ..] (jobs s.config keys)
      worker v6 = do
        client <- Network.new s.config (unknownNetwork cfg) metrics v6
        schedule client v6 epoch tasks
  race_ (atomically changed) (mapConcurrently_ worker [False, True])
  where
    -- Give local and configured paths, then a configured broker, a head start.
    grace = if null cfg.nats then 2 else 10
    -- Rebuild the queue on a change in demand. Finishing one lookup
    -- only moves that job to its next deadline.
    schedule client v6 epoch tasks = rebuild IM.empty 0 True
      where
        rebuild timers outages preferWrite = do
          work <- atomically $ do
            w <- readTVar s.interest >>= maybe retry pure
            check (S.member v6 w.families && not (M.null w.waiting))
            pure w
          let pending (i, job) = do
                since <- M.lookup job.name work.waiting
                let prior = IM.lookup i timers
                    next = case prior of
                      Just t | t.attempted >= since -> t.due
                      _ -> since + grace
                case job.action of
                  Lookup remote -> do
                    guard (S.notMember remote work.reached)
                    pure ((next, i), job)
                  Publish -> do
                    let due = case prior of
                          Just t | t.sent /= Just work.local -> min next (max (since + grace) (t.attempted + 4))
                          _ -> next
                    pure ((due, i), job)
              queue = M.fromList [entry | job <- tasks, Just entry <- [pending job]]
          drain work timers outages preferWrite (M.partition publishing queue)
        drain work timers outages preferWrite queues = do
          let restart = rebuild timers outages preferWrite
              waitChange = readTVar s.interest >>= check . (/= Just work)
          now <- bootTime
          case nextJob now preferWrite queues of
            Nothing -> atomically waitChange >> restart
            Just (entry@(at, i), job) -> do
              changed <-
                if now >= at
                  then (/= Just work) <$> readTVarIO s.interest
                  else
                    D.waiting s.history ("DHT " <> D.family v6) "next scheduled job" at $
                      isJust <$> timeout (ceiling (1e6 * (at - now))) (atomically waitChange)
              if changed
                then restart
                else do
                  let previous = do
                        timer <- IM.lookup i timers
                        guard (timer.attempted >= work.waiting M.! job.name)
                        pure timer
                  (timer, failures) <- perform s epoch client work job previous outages
                  let (writes, reads') = queues
                      move = M.insert (timer.due, i) job . M.delete entry
                      next = if publishing job then (move writes, reads') else (writes, move reads')
                  drain work (IM.insert i timer timers) failures (not (publishing job)) next

data Progress = Updated | Confirming | Miss

perform :: State -> Int -> Network.Client -> Interest -> Job -> Maybe Schedule -> Int -> IO (Schedule, Int)
perform s epoch client work job prior outages = do
  let update = case job.action of Publish -> Just work.local; Lookup _ -> Nothing
  started <- bootTime
  answer <- trySync (Network.exchange (Network.onUplink client work.local) job.slot update)
  finished <- bootTime
  wall <- R.clock
  let result = either (const Network.Unavailable) id answer
  progress <- atomically $ do
    (current, _) <- readTVar s.generation
    if epoch /= current
      then pure Miss
      else case (job.action, result) of
        (Publish, Network.Stored) -> writeTVar s.published (Just finished) >> pure Updated
        (Lookup _, Network.Invalid) -> writeTVar s.lookedUp (Just finished) >> pure Miss
        (Lookup remote, Network.Read found) -> do
          writeTVar s.lookedUp (Just finished)
          case found of
            Just (serial, ad) | ad.identity /= work.local.identity -> remember s remote finished wall serial ad
            _ -> pure Miss
        _ -> pure Miss
  let misses = case progress of
        Updated -> 0
        Confirming -> 1
        Miss -> min 4 (1 + maybe 0 (.misses) prior)
      interval = if isJust update && misses == 0 then 150 else 3 * 2 ^ misses
  delay <- randomRIO (interval, interval * 1.25)
  let (operation, label) = if isJust update then (T.DhtPublish, " publish") else (T.DhtLookup, " lookup")
      (outcome, message) = case result of
        Network.Stored -> (T.Published, "stored")
        Network.Read (Just _) -> (T.Found, "verified record")
        Network.Read Nothing -> (T.NoRecord, "no record")
        Network.Invalid -> (T.InvalidRecord, "invalid or expired record")
        Network.Refused -> (T.Rejected, "no node accepted the write")
        Network.Unavailable -> (T.Offline, "no reachable storage nodes")
  T.dhtResult client.metrics (if client.ipv6 then T.IPv6 else T.IPv4) operation outcome
  D.observe s.history ("DHT " <> D.family client.ipv6 <> label) message Nothing
  failures <- case result of
    -- DNS and bootstrap failures are shared by all jobs on this family,
    -- including the very first lookups at boot.
    Network.Unavailable -> do
      let retryAfter = 3000000 * 2 ^ outages
      pause <- randomRIO (div retryAfter 2, retryAfter)
      D.waiting s.history ("DHT " <> D.family client.ipv6) "backing off" (finished + fromIntegral pause / 1e6) (threadDelay pause)
      pure (min 4 (outages + 1))
    _ -> pure 0
  pure (Schedule started (finished + delay) misses update, failures)

-- An old replica or repeated copy cannot replace newer data or renew
-- the deadline. The first observation starts the wait for a direct path.
remember :: State -> Remote -> Double -> Integer -> Integer -> Advert -> STM Progress
remember s remote now wall serial ad = do
  known <- readTVar s.hints
  let prior = M.lookup remote known
  case R.validFor wall (maybe 0 (.serial) prior) serial of
    -- A newly discovered peer may be about to publish a different
    -- mapping or TURN allocation. Do not back off past the next relay
    -- retry just because two lookups saw the same signed record.
    Nothing | Just h <- prior, serial == h.serial, now < h.expires, now - h.since < 45 -> pure Confirming
    Nothing -> pure Miss
    Just ttl -> do
      let since = case prior of
            Just h | h.expires > now && h.advert.identity == ad.identity -> h.since
            _ -> now
      writeTVar s.hints (M.insert remote (Hint ad serial (now + ttl) since now) known)
      pure Updated
