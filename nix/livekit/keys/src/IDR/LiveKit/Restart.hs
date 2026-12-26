-- Runtime credentials can change without a new unit definition. A
-- cancelled restart leaves the previous invocation's private copy pinned.
module IDR.LiveKit.Restart (retry) where

import Control.Concurrent (threadDelay)
import Control.Monad (guard, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import GHC.Generics (Generic)
import IDR.Common.File (optionalFile, readOptionalFile, readRegularFile)
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (tryChild)
import IDR.Common.Readiness (rolloutDefinition)
import IDR.Common.State (readJson)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))

data Settings = Settings
  { unit :: String,
    result :: FilePath,
    credentials :: Map String FilePath,
    systemctl :: FilePath
  }
  deriving (Generic)

instance FromJSON Settings

data Attempt = Attempt {invocation :: String, job :: Int, generation :: Text, failed :: Bool}
  deriving (Eq)

instance FromJSON Attempt where
  parseJSON = withObject "mesh restart" $ \o -> do
    thisVersion o
    phase <- o .: "phase"
    action <- o .: "action"
    guard (elem phase (["waiting", "draining", "failed"] :: [Text]))
    guard (elem action (["restart", "try-restart"] :: [Text]))
    Attempt <$> o .: "invocation" <*> o .: "job" <*> o .: "generation" <*> pure (phase == "failed")

-- A changed definition belongs to the deployment's own rollout. A stop
-- or a restart with the right keys needs no intervention.
pending :: Settings -> IO (Maybe Attempt)
pending s = do
  let directory = "/run/credentials" </> s.unit ++ ".service"
      target = withObject "mesh rollout" (.: "generation")
      stale (name, source) = do
        loaded <- readOptionalFile (directory </> name)
        desired <- readOptionalFile source
        pure ((/=) <$> loaded <*> desired)
  raw <- readOptionalFile s.result
  case raw >>= decodeStrict' of
    Nothing -> pure Nothing
    Just attempt -> do
      loaded <- rolloutDefinition directory
      profile <- optionalFile (readRegularFile ("/etc/idr-mesh/rolling" </> s.unit ++ ".json"))
      changed <- traverse stale (Map.toList s.credentials)
      pure $ do
        desired <- profile >>= decodeStrict' >>= parseMaybe target
        guard (loaded == Just desired && attempt.generation == desired)
        -- A restart must be able to load the complete set.
        sequence changed >>= guard . or
        pure attempt

data Consumer = Steady | Busy | Gone
  deriving (Eq)

-- Check busy jobs only for an admission failure with a real mismatch.
-- Systemd also rejects conflicting jobs submitted after this observation.
consumer :: Settings -> Attempt -> IO Consumer
consumer s attempt = do
  (code, raw, _) <- tryChild s.systemctl ["show", "--all", "-p", "ActiveState,Job,InvocationID", s.unit ++ ".service"] ""
  let fields = lines raw
      state
        | code /= ExitSuccess = Busy
        | notElem ("InvocationID=" ++ attempt.invocation) fields = Gone
        | elem "ActiveState=active" fields && elem "Job=" fields = Steady
        | otherwise = Busy
  pure state

retry :: FilePath -> IO ()
retry file = do
  s <- readJson file
  let request args = do
        (code, _, _) <- tryChild s.systemctl ("--job-mode=fail" : args) ""
        pure (code == ExitSuccess)
      resubmit attempt again =
        consumer s attempt >>= \case
          Gone -> pure ()
          Busy -> again
          Steady -> do
            -- A cancelled restart can leave its drain companion stopped.
            armed <- request ["start", "idr-mesh-drain@" ++ s.unit ++ ".service"]
            latest <- pending s
            steady <- consumer s attempt
            when (armed && latest == Just attempt && steady == Steady) $ do
              logLine ("Retrying the LiveKit credential restart of " ++ s.unit ++ " after cancelled job " ++ show attempt.job)
              _ <- request ["--no-block", "try-restart", s.unit ++ ".service"]
              pure ()
            again
      check delay =
        pending s >>= \case
          Nothing -> pure ()
          -- An atomic replacement of result.json can occur while this
          -- service runs. Follow the attempt until it settles.
          Just attempt | not attempt.failed -> threadDelay 2000000 >> check delay
          Just attempt -> do
            -- Give the cancelling drain hook time to release the reservation.
            -- A rollback during this interval may restore the loaded key.
            threadDelay (delay * 1000000)
            latest <- pending s
            if latest == Just attempt
              then resubmit attempt (check (min 60 (delay * 2)))
              else check delay
  check 5
