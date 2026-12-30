module Main (main) where

import Api (Api, Job (..), Plan (..), Registration (..))
import Api qualified
import Control.Concurrent.Async (Async, async, poll, waitCatch, waitCatchSTM, withAsync)
import Control.Concurrent.STM
import Control.Exception (bracket, bracketOnError, finally, onException)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (FromJSON, Value, eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseEither)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as L
import Data.Foldable (asum, traverse_)
import Data.List (isSuffixOf, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import MAlonzo.Code.Admission (admit)
import Network.Socket qualified as S
import System.CPUTime (getCPUTime)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.Environment (getArgs, getEnv)
import System.FilePath ((</>))
import System.IO (BufferMode (NoBuffering), Handle, IOMode (ReadWriteMode), hClose, hSetBuffering)
import System.Posix.Signals (Handler (Catch), installHandler, sigTERM)
import Text.Read (readMaybe)
import Webhook qualified
import Worker qualified

load :: (FromJSON a) => FilePath -> IO a
load path = B.readFile path >>= either (const $ fail ("Invalid " ++ path)) pure . eitherDecodeStrict'

type Seconds = Double

now :: IO Seconds
now = (/ 1e9) . fromIntegral <$> getMonotonicTimeNSec

data Phase = Submitting | Queued | Started | Declared | Cancelling deriving (Eq)

data Result = Finished | Cancelled | NoTask | Failed deriving (Eq)

data Slot = Slot
  { registration :: Registration,
    phase :: TVar Phase,
    since :: Seconds,
    task :: Async Result
  }

type Slots = Map Text Slot

data Dispatcher = Dispatcher
  { plan :: Plan,
    api :: Api,
    settings :: Value,
    state :: FilePath,
    stopping :: TVar Bool,
    notifications :: TVar Int
  }

pause :: Dispatcher -> Int -> IO Bool
pause d seconds = pauseUntil d seconds retry

pauseUntil :: Dispatcher -> Int -> STM () -> IO Bool
pauseUntil d seconds wake = do
  timer <- registerDelay (seconds * 1000000)
  atomically $ do
    halt <- readTVar d.stopping
    due <- readTVar timer
    check (halt || due) `orElse` wake
    pure halt

-- Keep one generation number, so a burst or a notification during a scan
-- needs just one more scan. Bound queue checks to at most one per second.
waitNext :: Dispatcher -> Slots -> Int -> Bool -> IO Bool
waitNext d slots generation idle = case d.plan.webhook of
  Nothing -> pause d d.plan.pollInterval
  Just hook -> do
    let interval = if idle then hook.idleInterval else d.plan.pollInterval
        delivery = readTVar d.notifications >>= check . (/= generation)
        completed = asum (map (void . waitCatchSTM . task) (Map.elems slots))
    stop <- pause d 1
    if stop || interval == 1 then pure stop else pauseUntil d (interval - 1) (delivery `orElse` completed)

-- Until a one-job runner has claimed a job, Forgejo can keep its registration
-- indefinitely. Keep only the identity needed for recovery, never the token.
remember :: Dispatcher -> Registration -> IO FilePath
remember d reg = do
  let path = d.state </> show reg.number ++ ".json"
  file <- File.privateFile path
  File.write File.Durable Nothing file $
    L.toStrict $
      encode $
        object ["version" .= (1 :: Int), "endpoint" .= d.plan.endpoint, "number" .= reg.number, "uuid" .= reg.uuid]
  pure path

recover :: Dispatcher -> IO ()
recover d = do
  entries <- listDirectory d.state
  forM_ (filter (".json" `isSuffixOf`) entries) $ \entry -> do
    let path = d.state </> entry
        parse = withObject "registration" $ \o -> do
          version <- o .: "version"
          endpoint <- o .: "endpoint"
          unless (version == (1 :: Int) && endpoint == d.plan.endpoint) $ fail "unexpected owner"
          Registration <$> o .: "number" <*> o .: "uuid"
    receipt <- load path
    reg <- either (const $ fail ("Invalid registration in " ++ path)) pure (parseEither parse receipt)
    Api.retire d.api reg
    File.removeIfExists path

openWorker :: FilePath -> IO Handle
openWorker path = bracketOnError (S.socket S.AF_UNIX S.Stream S.defaultProtocol) S.close $ \sock -> do
  S.connect sock (S.SockAddrUnix path)
  S.socketToHandle sock ReadWriteMode

run :: Dispatcher -> Job -> Registration -> Text -> TVar Phase -> IO Result
run d job reg token phase = bracket (openWorker d.plan.socket) hClose $ \channel -> do
  hSetBuffering channel NoBuffering
  let payload = object ["url" .= d.plan.url, "settings" .= d.settings, "handle" .= job.handle, "uuid" .= reg.uuid, "token" .= token]
      cancel = atomically (readTVar phase >>= check . (== Cancelling)) >> B.hPutStr channel "x"
      report = do
        message <- B.hGetLine channel
        logLine ("job " ++ show job.jobId ++ " " ++ B.unpack message)
        let advance p = atomically $ modifyTVar' phase (\old -> if old `elem` [Submitting, Queued] then p else old)
        case B.stripPrefix "exit " message of
          Just code -> do
            current <- readTVarIO phase
            pure $ case readMaybe (B.unpack code) :: Maybe Int of
              _ | current == Cancelling -> Cancelled
              Just 0 -> Finished
              Just 2 -> NoTask
              _ -> Failed
          Nothing -> do
            when ("accepted " `B.isPrefixOf` message) $ advance Queued
            when (message == "started") $ advance Started
            report
  B.hPutStrLn channel (L.toStrict (encode payload))
  withAsync cancel (const report)

submit :: Dispatcher -> Slots -> Job -> IO Slots
submit d slots job = do
  stopping <- readTVarIO d.stopping
  if stopping || not (admit job.waiting (Map.member job.handle slots) (fromIntegral (Map.size slots)) (fromIntegral d.plan.capacity))
    then pure slots
    else do
      (reg, token) <- Api.register d.api d.plan job
      path <- remember d reg `onException` Api.retire d.api reg
      phase <- newTVarIO Submitting
      start <- now
      task <-
        async $
          run d job reg token phase `finally` do
            let cleanup = do
                  trySync (Api.retire d.api reg >> File.removeIfExists path) >>= \case
                    Right () -> pure ()
                    Left e -> do
                      logLine ("Retiring runner " ++ show reg.number ++ ": " ++ describe e)
                      halt <- pause d 10
                      unless halt cleanup
            cleanup
      pure (Map.insert job.handle (Slot reg phase start task) slots)

-- A job can finish between two polls. Leave an executor collecting its
-- outputs alone. Only a runner that never declared itself can be withdrawn.
withdraw :: Dispatcher -> Map Text Bool -> Slots -> IO ()
withdraw d waiting slots = forM_ (Map.toList slots) $ \(key, slot) -> do
  stage <- readTVarIO slot.phase
  when (stage `notElem` [Declared, Cancelling] && Map.lookup key waiting /= Just True) $ do
    idle <- Api.unused d.api slot.registration
    atomically $ writeTVar slot.phase (if idle then Cancelling else Declared)

drain :: Dispatcher -> Slots -> IO ()
drain d slots = do
  forM_ slots $ \slot -> do
    stage <- readTVarIO slot.phase
    when (stage `elem` [Submitting, Queued]) $ do
      pending <- trySync (Api.unused d.api slot.registration)
      -- A token rotation can cut off the old dispatcher. A queued
      -- allocation can still be cancelled locally in that case.
      let stop = either (const $ stage == Queued) id pending
      when stop $ atomically $ modifyTVar' slot.phase (\p -> if p == Started then p else Cancelling)
  traverse_ (waitCatch . task) slots

data Stats = Stats {polls :: !Int, failures :: !Int, launched :: !Int, errors :: !Int, missed :: !Int, lastSuccess :: !Integer, webhooks :: !Int}

observe :: File.PrivateFile -> Slots -> Stats -> Seconds -> IO ()
observe output slots stats duration = do
  stamp <- now
  cpu <- (/ 1e12) . fromInteger <$> getCPUTime
  phases <- traverse (readTVarIO . phase) slots
  let metric :: (Show a) => String -> a -> String
      metric name n = "idr_forgejo_runner_" ++ name ++ " " ++ show n
  File.write File.Atomic Nothing output $
    B.pack $
      unlines
        [ metric "polls_total" stats.polls,
          metric "webhooks_total" stats.webhooks,
          metric "poll_failures_total" stats.failures,
          metric "last_success_seconds" stats.lastSuccess,
          metric "poll_duration_seconds" duration,
          metric "cpu_seconds_total" (cpu :: Double),
          metric "submitted_total" stats.launched,
          metric "executor_errors_total" stats.errors,
          metric "unclaimed_total" stats.missed,
          metric "occupied" (Map.size slots),
          metric "queued" (Map.size (Map.filter (== Queued) phases)),
          metric "started" (Map.size (Map.filter (`elem` [Started, Declared]) phases)),
          metric "oldest_seconds" (maximum (0 : map (\s -> stamp - s.since) (Map.elems slots))),
          metric "oldest_queued_seconds" (maximum (0 : [stamp - s.since | (key, s) <- Map.toList slots, Map.lookup key phases == Just Queued]))
        ]

retryDelay :: Dispatcher -> Int
retryDelay d = max 10 d.plan.pollInterval

-- Forgejo may still list jobs blocked by a concurrency group. Give each
-- waiting attempt its place when first seen. A retry rejoins when its
-- delay expires, behind earlier arrivals but ahead of later ones.
sync :: Dispatcher -> Slots -> Map Text Seconds -> IO (Slots, Map Text Seconds, Bool)
sync d busy readyAt = do
  snapshot <- trySync $ do
    jobs <- Api.jobs d.api
    let waiting = Map.fromList [(j.handle, j.waiting) | j <- jobs]
    withdraw d waiting busy
    pure jobs
  case snapshot of
    Left err -> logLine (describe err) >> pure (busy, readyAt, False)
    Right jobs -> do
      time <- now
      let waiting =
            [ (Map.findWithDefault time j.handle readyAt, j)
            | j <- jobs,
              j.waiting,
              not (T.null j.handle),
              Map.notMember j.handle busy
            ]
          priority (at, j) = (at, j.jobId)
          pending active = Map.fromList [(j.handle, at) | (at, j) <- waiting, Map.notMember j.handle active]
          add active ready
            | Map.size active < d.plan.capacity,
              (_, job) : rest <- ready =
                trySync (submit d active job) >>= \case
                  Left err -> do
                    logLine (describe err)
                    pure (active, Map.delete job.handle (pending active), False)
                  Right active' -> add active' rest
            | otherwise = pure (active, pending active, True)
      add busy (sortOn priority (filter ((<= time) . fst) waiting))

dispatch :: Dispatcher -> IO ()
dispatch d = do
  output <- File.privateFile "dispatch.prom"
  let loop slots pending stats = do
        started <- now
        generation <- readTVarIO d.notifications
        done <- traverse (poll . task) slots
        let busy = Map.intersection slots (Map.filter isNothing done)
            results = Map.mapMaybe id done
            count outcome = Map.size . Map.filter (== outcome)
            outcomes = fmap (either (const Failed) id) results
            cooldown = Map.filter (`elem` [Failed, NoTask]) outcomes
            retryAfter = (started + fromIntegral (retryDelay d)) <$ cooldown
        forM_ results $ \case
          Left e -> logLine ("Executor failed: " ++ describe e)
          _ -> pure ()
        (next, !waiting, ok) <- sync d busy (Map.union retryAfter pending)
        stamp <- if ok then floor <$> getPOSIXTime else pure stats.lastSuccess
        let updated =
              Stats
                (stats.polls + 1)
                (stats.failures + fromEnum (not ok))
                (stats.launched + Map.size next - Map.size busy)
                (stats.errors + count Failed outcomes)
                (stats.missed + count NoTask outcomes)
                stamp
                generation
        elapsed <- subtract started <$> now
        void $ trySync (observe output next updated elapsed)
        -- A delivery may arrive just before a waiting job becomes visible.
        -- Confirm it at the active interval before returning to idle.
        let idle = ok && Map.null next && Map.null waiting && generation == stats.webhooks
        -- A failed registration can leave a runner in Forgejo. Back off
        -- the whole endpoint even if more jobs or notifications arrive.
        stop <- if ok then waitNext d next generation idle else pause d (retryDelay d)
        if stop
          then drain d next
          else loop next waiting updated
      resume =
        trySync (recover d) >>= \case
          Right () -> loop Map.empty Map.empty (Stats 0 0 0 0 0 0 0)
          Left e -> do
            logLine ("Registration recovery: " ++ describe e)
            halt <- pause d 10
            unless halt resume
  resume

main :: IO ()
main =
  getArgs >>= \case
    ["dispatch", file] -> do
      stopping <- newTVarIO False
      void $ installHandler sigTERM (Catch (atomically $ writeTVar stopping True)) Nothing
      plan <- load file
      api <- Api.connect plan
      settings <- load "settings.json"
      state <- (</> plan.registry) <$> getEnv "STATE_DIRECTORY"
      createDirectoryIfMissing True state
      Webhook.listen plan.webhook plan.labels $ \notifications -> dispatch (Dispatcher plan api settings state stopping notifications)
    "worker" : argv -> Worker.worker argv
    "notify" : argv -> Worker.notify argv
    _ -> fail "Expected dispatch, worker or notify"
