module Main (main) where

import Api qualified
import Collections qualified
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Either (isLeft, lefts)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import Grants qualified
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors, tryChild)
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Authority = Local | Mesh FilePath FilePath [String] FilePath FilePath

data Settings = Settings
  { declaration :: FilePath,
    port :: Int,
    interval :: Int,
    metrics :: Maybe FilePath,
    authority :: Authority
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o -> do
    file <- o .: "declaration"
    lease <- o .:? "lease"
    check <- o .: "check"
    authority <- case (lease, check) of
      (Nothing, []) -> pure Local
      (Just path, cmd : args@["check", input, current, mine])
        | input == file ->
            pure (Mesh path cmd args current mine)
      _ -> fail "Invalid Weaviate mesh authority"
    Settings file <$> o .: "port" <*> o .: "interval" <*> o .:? "metrics" <*> pure authority

data Declaration = Declaration Collections.Collections Grants.Grants Bool

instance FromJSON Declaration where
  parseJSON value = withObject "declaration" (\o -> Declaration <$> o .: "collections" <*> parseJSON value <*> o .: "strict") value

held :: FilePath -> IO Bool
held file = do
  now <- getPOSIXTime
  raw <- readOptionalFile file
  let valid = withObject "lease" $ \o -> do
        thisVersion o
        mine <- o .: "held"
        end <- o .: "until"
        pure (mine && fromInteger end > now)
  pure ((raw >>= decodeStrict' >>= parseMaybe valid) == Just True)

-- Run the mesh checker once per pass. Before each write compare both
-- declarations it checked, including their generation, and verify the lease.
writer :: Authority -> Api.Api -> IO (Maybe Api.Api)
writer Local api = pure (Just (Api.guardWrites api (pure ())))
writer (Mesh lease cmd args current mine) api = do
  owns <- held lease
  if not owns
    then pure Nothing
    else do
      let snapshot = (,) <$> readOptionalFile current <*> readOptionalFile mine
          fresh = do
            raw <- readOptionalFile (takeDirectory (takeDirectory current) </> ".fresh.json")
            pure ((raw >>= decodeStrict' >>= parseMaybe thisVersion) == Just ())
      original <- snapshot
      (status, _, _) <- tryChild cmd args ""
      case original of
        (Just _, Just _) | status == ExitSuccess -> do
          let guard = do
                valid <- and <$> sequence [fresh, (== original) <$> snapshot, fresh, held lease]
                unless valid (fail "Weaviate provisioner lost its lease or declaration")
          pure (Just (Api.guardWrites api guard))
        _ -> pure Nothing

apply :: Declaration -> Api.Api -> IO ()
apply (Declaration collections grants strict) api = do
  when strict $ do
    info <- Api.get api "/users/own-info"
    let roles = parseMaybe (\o -> o .: "roles" >>= mapM (.: "name")) info :: Maybe [Text]
    unless (maybe False (elem "root") roles) $ fail "Strict Weaviate provisioning requires root"
  -- Incompatible schema changes must not block access revocations.
  errors <- lefts <$> mapM trySync [Grants.apply api grants, Collections.apply api collections]
  unless (null errors) $ fail (unlines (map describe errors))

report :: Settings -> Api.Api -> Int -> Bool -> Double -> Integer -> IO ()
report settings api runs failed elapsed success = forM_ settings.metrics $ \path -> do
  cpu <- getCPUTime
  (requests, writes) <- Api.counts api
  let row name value = "idr_weaviate_provision_" <> name <> " " <> show value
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

run :: Settings -> FilePath -> IO ()
run settings key = do
  limitDescriptors
  desired <- readDeclaration settings.declaration
  api <- Api.connect settings.port key
  let publish n failed elapsed success = do
        result <- trySync (report settings api n failed elapsed success)
        either (logLine . describe) pure result
      loop runs previous success retry = do
        writer settings.authority api >>= \case
          Nothing -> do
            when (previous /= Nothing) $ publish runs False 0 success
            threadDelay 2000000
            loop runs Nothing success 5
          Just active -> do
            start <- getMonotonicTime
            result <- trySync (apply desired active)
            elapsed <- subtract start <$> getMonotonicTime
            now <- floor <$> getPOSIXTime
            let failed = isLeft result
                message = either describe (const "Weaviate resources reconciled") result
                lastSuccess = if failed then success else now
            when (previous /= Just message) $ logLine message
            publish (runs + 1) failed elapsed lastSuccess
            threadDelay (1000000 * if failed then min settings.interval retry else settings.interval)
            loop (runs + 1) (Just message) lastSuccess (if failed then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

readDeclaration :: FilePath -> IO Declaration
readDeclaration path = either fail pure =<< eitherDecodeFileStrict' path

main :: IO ()
main =
  getArgs >>= \case
    ["--check", file] -> void (readDeclaration file)
    [path, key] -> do
      settings <- either fail pure =<< eitherDecodeFileStrict' path
      run settings key
    _ -> fail "usage: idr-weaviate-provision SETTINGS KEY | --check DECLARATION"
