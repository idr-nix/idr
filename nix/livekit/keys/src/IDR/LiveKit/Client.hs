-- One pass for all the clients in a workload. A mesh update and a local
-- deployment can arrive in either order. The last choice survives reboot
-- without storing another copy of either signing secret on disk.
module IDR.LiveKit.Client (select) where

import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (partitionEithers)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (..), listIfPresent, privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Revision, Stored (..), thisVersion)
import IDR.Common.State (encodeState, readJson, readState)
import IDR.LiveKit.Keys (SigningKey, issuer)
import MAlonzo.Code.IDR.LiveKit.Foreign qualified as Kernel
import System.FilePath (takeDirectory, takeExtension, (</>))
import System.Process (callProcess, readProcess)

data Settings = Settings {fresh :: FilePath, systemctl :: FilePath, unit :: String, entries :: [Entry], metrics :: Maybe FilePath}
  deriving (Generic)

instance FromJSON Settings

data Entry = Entry
  { name :: Text,
    candidates :: FilePath,
    active :: FilePath,
    saved :: FilePath,
    selection :: FilePath,
    reload :: String,
    credentials :: FilePath
  }
  deriving (Generic)

instance FromJSON Entry

data Choice = Choice {chosen :: Text, confirmed :: Maybe Revision, pendingSince :: Maybe Integer}
  deriving (Generic, Eq)

instance ToJSON Choice

instance FromJSON Choice

data Candidates = Candidates {current :: SigningKey, previous :: SigningKey}

instance FromJSON Candidates where
  parseJSON = withObject "LiveKit signing keys" $ \o ->
    thisVersion o >> Candidates <$> o .: "current" <*> o .: "previous"

-- The mesh removes its freshness mark before losing track of updates and
-- reinstalls it only after a fresh read. Never infer rollback from absence.
observe :: Settings -> IO (Map FilePath (Revision, Map Text Text))
observe cfg = do
  let fresh = do
        raw <- readOptionalFile cfg.fresh
        pure (isJust (raw >>= decodeStrict' >>= parseMaybe (withObject "fresh" thisVersion)))
      sources = Map.fromList [(entry.active, ()) | entry <- cfg.entries]
      load file () = do
        raw <- readOptionalFile file
        pure $ do
          Stored revision value <- raw >>= decodeStrict'
          keys <- parseMaybe (withObject "LiveKit active keys" $ \o -> thisVersion o >> o .: "keys") value
          pure (revision, keys)
  before <- fresh
  observed <- Map.mapMaybe id <$> Map.traverseWithKey load sources
  after <- fresh
  pure (if before && after then observed else Map.empty)

-- The input survives selector restarts. Only remove a file when the
-- service definition has dropped that client, regardless of mesh state.
prune :: [FilePath] -> IO ()
prune [] = pure ()
prune paths@(path : _) = do
  let root = takeDirectory path
      keep = Set.fromList paths
  files <- listIfPresent root
  forM_ files $ \file ->
    when (takeExtension file == ".json" && Set.notMember (root </> file) keep) $
      removeIfExists (root </> file)

report :: FilePath -> [(Entry, Choice)] -> IO ()
report path clients = do
  let line (entry, choice) =
        "idr_livekit_client_pending_since_seconds{client=\"" ++ T.unpack entry.name ++ "\"} " ++ show (fromMaybe 0 choice.pendingSince)
      text = BS.pack (unlines (map line clients))
  previous <- readOptionalFile path
  unless (previous == Just text) $ do
    metric <- privateFile path
    write Atomic (Just 0o644) metric text

select :: FilePath -> IO ()
select file = do
  cfg <- readJson file
  active <- observe cfg
  prune (map selection cfg.entries)
  prune (map saved cfg.entries)
  now <- floor <$> getPOSIXTime
  results <- forM cfg.entries $ \entry -> trySync $ do
    pair :: Candidates <- decodeFileStrict' entry.candidates >>= maybe (fail "Invalid LiveKit credential candidates") pure
    lastChoice <- readState 1 entry.saved
    let candidate = do
          (revision, issuers) <- Map.lookup entry.active active
          issuerId <- Map.lookup entry.name issuers
          if Just revision < (lastChoice >>= confirmed)
            then Nothing
            else Just (Choice issuerId (Just revision) Nothing)
        matches key choice = (chosen <$> choice) == Just (issuer key)
        available choice = matches pair.current choice || matches pair.previous choice
        selected
          | Kernel.useCurrent (matches pair.current candidate) (matches pair.previous candidate) (matches pair.current lastChoice) = pair.current
          | otherwise = pair.previous
        pending = Just (fromMaybe now (lastChoice >>= pendingSince))
        next
          | Just prior <- lastChoice, not (available lastChoice || available candidate) = prior {pendingSince = pending}
          | otherwise =
              Choice
                (issuer selected)
                (if available candidate then candidate >>= confirmed else lastChoice >>= confirmed)
                (if issuer pair.current == issuer selected then Nothing else pending)
    unless (Just next == lastChoice) $ do
      record <- privateFile entry.saved
      write Durable (Just 0o600) record (encodeState 1 next)
    if available (Just next)
      then do
        let bytes = BL.toStrict (encode selected)
        old <- readOptionalFile entry.selection
        unless (old == Just bytes) $ do
          output <- privateFile entry.selection
          write Atomic (Just 0o600) output bytes
        published <- readOptionalFile entry.credentials
        pure (entry, next, Just (bytes, published))
      else pure (entry, next, Nothing)

  -- At boot idr-secrets has skipped the missing inputs. Produce the
  -- selected files before the application can start. Subsequent changes
  -- follow each input's reload target, which also updates derived secrets.
  let (errors, updates) = partitionEithers results
      expected = [(entry.credentials, bytes) | (entry, _, Just (bytes, previous)) <- updates, previous /= Just bytes]
      changes = [entry.reload | (entry, _, Just (bytes, Just previous)) <- updates, previous /= bytes]
      blocked = ["Waiting for LiveKit to confirm an available key for " ++ T.unpack entry.name | (entry, _, Nothing) <- updates]
      pending (path, bytes) = (/= Just bytes) <$> readOptionalFile path
      request targets
        | null targets = ["reload", "idr-secrets.service"]
        | otherwise = "try-reload-or-restart" : targets
      regenerate targets = do
        callProcess cfg.systemctl (["--no-block" | not (null targets)] ++ request targets)
        -- An application waiting for the selector must start with the
        -- new bytes, after their notifications. Waiting for the targets
        -- themselves could also wait for that application's reload.
        callProcess cfg.systemctl ["start", "idr-secrets-notify.service"]
        filterM pending expected
  unless (null expected) $ do
    state <- T.strip . T.pack <$> readProcess cfg.systemctl ["show", "-P", "ActiveState", cfg.unit ++ ".service"] ""
    if elem state ["active", "refreshing", "reloading", "deactivating"]
      -- The running unit's rolling stop can itself hold up the generator.
      then callProcess cfg.systemctl ("--no-block" : request changes)
      else do
        -- A concurrent selector's reload job may have coalesced with ours
        -- after its generator had already passed one of these files.
        missing <- regenerate changes
        unless (null missing) $
          regenerate [] >>= \case
            [] -> pure ()
            (path, _) : _ -> fail ("Waiting for LiveKit credentials in " ++ path)
  forM_ cfg.metrics $ \path ->
    trySync (report path [(entry, choice) | (entry, choice, _) <- updates]) >>= either (logLine . describe) pure
  -- An unavailable signing pair must not suppress another client's change.
  unless (null errors && null blocked) $ fail (unlines (map describe errors ++ blocked))
