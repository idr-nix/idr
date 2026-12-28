module Main (main) where

import Api qualified
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors, tryChild)
import Projects qualified
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Settings = Settings
  { declaration :: FilePath,
    port :: Int,
    context :: Text,
    token :: Bool,
    interval :: Int,
    metrics :: Maybe FilePath,
    check :: [FilePath]
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o ->
    Settings <$> o .: "declaration" <*> o .: "port" <*> o .: "context" <*> o .: "token" <*> o .: "interval" <*> o .:? "metrics" <*> o .: "check"

-- Only the active singleton runs this controller. A stale candidate taking
-- over must still respect any later declaration from the other machines.
writer :: Settings -> Api.Api -> IO (Maybe Api.Api)
writer Settings {check = []} api = pure (Just (Api.guardWrites api (pure ())))
writer Settings {declaration, check = cmd : args@["check", input, current, mine]} api
  | declaration == input = do
      let snapshot = (,) <$> readOptionalFile current <*> readOptionalFile mine
          fresh = do
            marker <- readOptionalFile (takeDirectory (takeDirectory current) </> ".fresh.json")
            pure (isJust (marker >>= decodeStrict' >>= parseMaybe thisVersion))
      original <- snapshot
      (status, _, _) <- tryChild cmd args ""
      case original of
        (Just _, Just _) | status == ExitSuccess -> do
          let guard = do
                valid <- and <$> sequence [fresh, (== original) <$> snapshot, fresh]
                unless valid $ fail "SonarQube declaration is no longer current"
          pure (Just (Api.guardWrites api guard))
        _ -> pure Nothing
writer _ _ = fail "Invalid SonarQube declaration check"

report :: Settings -> Api.Api -> Int -> Bool -> Double -> Integer -> IO ()
report settings api runs failed elapsed success = forM_ settings.metrics $ \path -> do
  cpu <- getCPUTime
  (requests, writes) <- Api.counts api
  let row name value = "idr_sonarqube_provision_" <> name <> " " <> show value
      metrics =
        [ row "reconciliations_total" runs,
          row "requests_total" requests,
          row "writes_total" writes,
          row "failed" (fromEnum failed),
          row "duration_seconds" elapsed,
          row "last_success_timestamp_seconds" success,
          row "cpu_seconds_total" (fromIntegral cpu / 1e12 :: Double)
        ]
  file <- privateFile path
  write Atomic (Just 0o644) file (BS.pack (unlines metrics))

readDeclaration :: FilePath -> IO Projects.Declaration
readDeclaration file = either fail pure =<< eitherDecodeFileStrict' file

run :: Settings -> FilePath -> IO ()
run settings credential = do
  limitDescriptors
  desired <- readDeclaration settings.declaration
  api <- Api.connect settings.port settings.context settings.token credential
  let publish runs failed elapsed success = do
        result <- trySync (report settings api runs failed elapsed success)
        either (logLine . describe) pure result
      loop runs previous success retry = do
        writer settings api >>= \case
          Nothing -> do
            when (isJust previous) $ publish runs False 0 success
            threadDelay 2000000
            loop runs Nothing success 5
          Just active -> do
            start <- getMonotonicTime
            result <- trySync (Projects.apply active desired)
            elapsed <- subtract start <$> getMonotonicTime
            now <- floor <$> getPOSIXTime
            let failure = either (Just . describe) (const Nothing) result
                message = maybe "SonarQube resources reconciled" id failure
                lastSuccess = if isJust failure then success else now
                delay = if isJust failure then min settings.interval retry else settings.interval
            when (previous /= Just message) $ logLine message
            publish (runs + 1) (isJust failure) elapsed lastSuccess
            threadDelay (1000000 * delay)
            loop (runs + 1) (Just message) lastSuccess (if isJust failure then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

main :: IO ()
main =
  getArgs >>= \case
    ["--check", file] -> void (readDeclaration file)
    [path, credential] -> do
      settings <- either fail pure =<< eitherDecodeFileStrict' path
      run settings credential
    _ -> fail "usage: idr-sonarqube-provision SETTINGS CREDENTIAL | --check DECLARATION"
