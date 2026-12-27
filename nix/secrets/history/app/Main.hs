module Main (main) where

import Control.Exception (evaluate, throwIO)
import Control.Monad (unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), encode, object, (.=))
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy.Char8 qualified as B
import Data.Either (isRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set qualified as S
import Data.Text.Encoding qualified as Text
import Data.Time.Clock.POSIX (getPOSIXTime)
import Deadline (waitUntil)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (trySync)
import IDR.Common.Process (callChild)
import IDR.Common.State (Held (..), encodeState, readHeld, readJson)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import System.Directory (renameFile)
import System.Environment (getArgs, getEnv)
import System.FilePath ((</>))
import System.IO (stderr)
import System.Posix.Files (fileGroup, fileMode, fileOwner, getSymbolicLinkStatus, setFileMode, setOwnerAndGroup)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Types (GroupID)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Posix.User (getAllGroupEntries, getGroupEntryForName, groupID, groupName)
import System.Timeout (timeout)

data Batch = Batch {active :: S.Set FilePath, jobs :: [Job]} deriving (Generic, FromJSON)

-- The operator published this generation and its immediate predecessor
-- together. All machines, including replacements, use the same deadline.
data Issuer = Issuer {path :: FilePath, promoted :: Integer, lifetime :: Integer}
  deriving (Generic, FromJSON)

data Job = Job
  { input :: FilePath,
    output :: FilePath,
    origin :: String,
    group :: String,
    retainFor :: Integer,
    issuer :: Maybe Issuer,
    optional :: Bool
  }
  deriving (Generic, FromJSON)

-- Retain bytes, including NULs and trailing newlines. Never display them
-- in diagnostics, even if the state cannot be decoded.
newtype Secret = Secret ByteString deriving (Eq)

instance ToJSON Secret where
  toJSON (Secret bytes) = toJSON (Text.decodeUtf8 (Base64.encode bytes))

instance FromJSON Secret where
  parseJSON value = do
    encoded <- parseJSON value
    either (const (fail "Invalid stored secret")) (pure . Secret) (Base64.decode (Text.encodeUtf8 encoded))

data Pending = Pending {value :: Secret, expires :: Integer}
  deriving (Generic, Eq, FromJSON, ToJSON)

data Record = Record {origin :: String, current :: Secret, pending :: Maybe Pending}
  deriving (Generic, Eq, FromJSON, ToJSON)

type History = Map FilePath Record

-- Keep telemetry local and bounded. Neither errors nor secret identities
-- are part of an event. A phase includes any helpers it waited for.
measure :: String -> Int -> IO a -> IO a
measure phase count action = do
  let cpu = do
        t <- getProcessTimes
        pure (sum [realToFrac (f t) | f <- [userTime, systemTime, childUserTime, childSystemTime]] :: Double)
  started <- getMonotonicTime
  before <- cpu
  result <- trySync action
  void . trySync . timeout 50000 $ do
    elapsed <- subtract started <$> getMonotonicTime
    ticks <- getSysVar ClockTick
    used <- subtract before <$> cpu
    B.hPutStrLn stderr . encode $
      object
        [ "event" .= ("idr-secret-history" :: String),
          "phase" .= phase,
          "count" .= count,
          "seconds" .= elapsed,
          "cpu" .= (used / fromIntegral ticks),
          "success" .= isRight result
        ]
  either throwIO pure result

published :: Record -> Secret
published record = maybe record.current (.value) record.pending

nowNanos :: IO Integer
nowNanos = ceiling . (* 1000000000) <$> getPOSIXTime

readPrivate :: (FromJSON a) => FilePath -> IO (Maybe a)
readPrivate path =
  readHeld 1 parseJSON path >>= \case
    Absent -> pure Nothing
    Held value -> pure (Just value)
    Unusable _ -> fail ("Invalid secret history at " ++ path)

-- Readers of one source share a snapshot, even if its writer replaces it
-- during generation. For another retained value use the preceding job's
-- result, since the file still holds the old value until the batch commits.
observe :: Batch -> History -> IO History
observe batch old = do
  now <- nowNanos
  let deadline job issuer = if issuer.promoted == 0 then 0 else (issuer.promoted + min issuer.lifetime job.retainFor) * 1000000000
      external =
        M.fromListWith (&&) $
          [(j.input, j.optional) | j <- batch.jobs, S.notMember j.input batch.active]
            ++ [(i.path, False) | j <- batch.jobs, Just i <- [j.issuer], now < deadline j i]
      readInput path optional = do
        let readBytes = Secret <$> File.readRegularFile path
        if optional then File.optionalFile readBytes else Just <$> readBytes
  inputs <- M.traverseWithKey readInput external
  let update history job =
        let observed = M.findWithDefault (published <$> M.lookup job.input history) job.input inputs
            next = case job.issuer of
              Nothing -> rotate now job observed
              -- First enrollment can occur halfway through a rotation that
              -- the machine observed locally. Finish only that existing
              -- interval, never start a local one from a published value.
              Just i
                | i.promoted == 0,
                  job.retainFor > 0,
                  Just r <- M.lookup job.output old,
                  r.origin == job.origin,
                  Just r.current == observed ->
                    rotate now job observed
              Just i ->
                let untilNanos = deadline job i
                    prior = M.lookup i.path inputs >>= id
                    pending = prior >>= \oldValue -> Policy.previous () True now untilNanos (Pending oldValue untilNanos) Nothing
                 in const ((\value -> Record job.origin value pending) <$> observed)
         in M.alter next job.output history
  evaluate (foldl' update (M.restrictKeys old batch.active) batch.jobs)

rotate :: Integer -> Job -> Maybe Secret -> Maybe Record -> Maybe Record
rotate now job observed (Just record)
  | record.origin == job.origin =
      let current = fromMaybe record.current observed
          changed = current /= record.current
          deadline = if changed then now + job.retainFor * 1000000000 else maybe 0 (.expires) record.pending
          pending = Policy.previous () changed now deadline (Pending record.current deadline) record.pending
       in Just (Record job.origin current pending)
rotate _ job observed _ = (\value -> Record job.origin value Nothing) <$> observed

publish :: Map String GroupID -> History -> Job -> IO ()
publish groups history job = case M.lookup job.output history of
  Nothing -> File.removeIfExists job.output
  Just record -> do
    let Secret bytes = published record
    found <- File.readOptionalFile job.output
    group <- maybe (groupID <$> getGroupEntryForName job.group) pure (M.lookup job.group groups)
    intact <-
      if found == Just bytes
        then do
          status <- getSymbolicLinkStatus job.output
          pure (fileOwner status == 0 && fileGroup status == group && fileMode status .&. 0o7777 == 0o440)
        else pure False
    unless intact $ do
      -- Only idr-secrets.service generates files here, in dependency order.
      let staging = "/run/idr-secrets/.secret"
      file <- File.privateFile staging
      File.write File.Atomic (Just 0o600) file bytes
      setOwnerAndGroup staging 0 group
      setFileMode staging 0o440
      renameFile staging job.output

deadlineFile :: FilePath
deadlineFile = "/run/idr-secrets-expiry.json"

-- A retry or reboot can always reconstruct issuer-published values from
-- SOPS. Keep just their deadlines in /run until the notifier schedules them.
issuerFile :: FilePath
issuerFile = "/run/idr-secrets-published.json"

readDeadlines :: IO (Map FilePath Integer)
readDeadlines = fromMaybe M.empty <$> readPrivate issuerFile

-- The waiter is ordered after the notifier. Queue its job before
-- publishing the deadline so a rejected job can be retried.
schedule :: FilePath -> IO ()
schedule directory = do
  entries <- readHistory directory
  deadlines <- readDeadlines
  previous <- readPrivate deadlineFile
  now <- nowNanos
  let next = case M.elems deadlines ++ mapMaybe (fmap (.expires) . (.pending)) (M.elems entries) of
        [] -> Nothing
        pending -> Just (minimum pending)
      -- A deadline can pass during generation. Recheck it even if the
      -- expiring waiter is still exiting from its request to systemd.
      action
        | Just at <- next, previous == next, at > now = "start"
        | otherwise = "restart"
  unless (previous == Nothing && next == Nothing) $
    callChild "systemctl" ["--no-block", action, "idr-secrets-expire.service"]
  when (previous /= next) $ do
    case next of
      Nothing -> File.removeIfExists deadlineFile
      Just at -> do
        file <- File.privateFile deadlineFile
        File.write File.Atomic (Just 0o600) file (encodeState 1 at)

readHistory :: FilePath -> IO History
readHistory directory = fromMaybe M.empty <$> readPrivate (directory </> "history.json")

apply :: Batch -> IO ()
apply batch = do
  directory <- getEnv "STATE_DIRECTORY"
  let count = length batch.jobs
  (old, updated) <- measure "observe" count $ do
    old <- readHistory directory
    updated <- observe batch old
    pure (old, updated)
  let migrating j i = i.promoted == 0 && isJust (M.lookup j.output updated >>= (.pending))
      issued = S.fromList [j.output | j <- batch.jobs, Just i <- [j.issuer], not (migrating j i)]
      persistent = M.withoutKeys updated issued
      keep = S.difference batch.active (S.fromList (map (.output) batch.jobs))
      date r = (.expires) <$> r.pending
  -- Publish only after the state needed to finish a retry is durable.
  unless (persistent == old) $ measure "save" (M.size persistent) $ do
    file <- File.privateFile (directory </> "history.json")
    File.write File.Durable (Just 0o600) file (encodeState 1 persistent)
  saved <- readDeadlines
  let deadlines = M.union (M.restrictKeys saved keep) (M.mapMaybe date (M.restrictKeys updated issued))
  unless (deadlines == saved) $ do
    file <- File.privateFile issuerFile
    File.write File.Atomic (Just 0o600) file (encodeState 1 deadlines)
  measure "publish" count $ do
    groups <- M.fromListWith (flip const) . map (\g -> (groupName g, groupID g)) <$> getAllGroupEntries
    mapM_ (publish groups updated) batch.jobs

main :: IO ()
main =
  getArgs >>= \case
    ["apply", manifest] -> readJson manifest >>= apply
    ["schedule", directory] -> measure "schedule" 1 (schedule directory)
    ["wait"] ->
      readPrivate deadlineFile
        >>= mapM_
          ( \at -> do
              measure "wait" 1 (waitUntil at)
              measure "expire" 1 (callChild "systemctl" ["reload-or-restart", "idr-secrets.service"])
          )
    _ -> fail "Expected apply MANIFEST, schedule DIRECTORY or wait"
