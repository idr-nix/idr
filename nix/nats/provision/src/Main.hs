module Main (main) where

import Api qualified
import Control.Concurrent (threadDelay)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (callChild, limitDescriptors, tryChild)
import Resources qualified
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Account = Account Api.Login Resources.Resources

instance FromJSON Account where
  parseJSON o = Account <$> parseJSON o <*> parseJSON o

type Declaration = Map String Account

data Authority = Local | Mesh FilePath FilePath FilePath FilePath [FilePath]

data Settings = Settings
  { declaration :: FilePath,
    url :: String,
    interval :: Int,
    metrics :: Maybe FilePath,
    authority :: Authority
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o -> do
    file <- o .: "declaration"
    check <- o .: "check"
    lease <- o .:? "lease"
    authority <- case (check, lease) of
      ([], Nothing) -> pure Local
      ([checker, "check", input, value, loaded], Just path)
        | file == input -> Mesh path checker value loaded <$> o .: "credentials"
      _ -> fail "Invalid NATS mesh declaration"
    Settings file <$> o .: "url" <*> o .: "interval" <*> o .:? "metrics" <*> pure authority

held :: FilePath -> IO Bool
held path = do
  now <- getPOSIXTime
  raw <- readOptionalFile path
  let valid = withObject "lease" $ \o -> do
        thisVersion o
        mine <- o .: "held"
        end <- o .: "until"
        pure (mine && fromInteger end > now)
  pure ((raw >>= decodeStrict' >>= parseMaybe valid) == Just True)

-- Check the credential snapshot of this process. During a rotation the
-- machine can already have recorded the next process's credentials.
prepare :: Settings -> FilePath -> IO (IO (Maybe (IO ())))
prepare Settings {authority = Local} _ = pure (pure (Just (pure ())))
prepare Settings {authority = Mesh lease checker value loaded files, declaration} dir = do
  callChild checker ("seal" : loaded : declaration : map (dir </>) files)
  let fresh = do
        marker <- readOptionalFile (takeDirectory (takeDirectory value) </> ".fresh.json")
        pure (isJust (marker >>= decodeStrict' >>= parseMaybe thisVersion))
      -- The sealed declaration is fixed. Reuse the check between writes
      -- only while that same generation is still current and fresh.
      guardWrite original = do
        valid <- and <$> sequence [fresh, (== original) <$> readOptionalFile value, fresh, held lease]
        unless valid $ fail "Lost NATS declaration or lease"
  pure $ do
    owns <- held lease
    if not owns
      then pure Nothing
      else do
        original <- readOptionalFile value
        (status, _, _) <- tryChild checker ["check", declaration, value, loaded] ""
        pure $ if status == ExitSuccess && isJust original then Just (guardWrite original) else Nothing

apply :: Declaration -> String -> FilePath -> Api.Counters -> IO () -> IO ()
apply accounts url dir counters guardWrite = do
  failures <- forM (Map.toList accounts) $ \(name, Account login resources) -> do
    result <- trySync $ Api.withAccount url dir counters guardWrite login (\api -> Resources.apply api resources)
    pure $ either (Just . ((name ++ ": ") ++) . describe) (const Nothing) result
  unless (null (catMaybes failures)) $ fail (unlines (catMaybes failures))

report :: FilePath -> Api.Counters -> Int -> Bool -> Double -> Integer -> IO ()
report path counters runs failed elapsed success = do
  cpu <- getCPUTime
  (requests, writes) <- Api.counts counters
  let row name value = "idr_nats_provision_" <> name <> " " <> show value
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
run settings dir = do
  limitDescriptors
  desired <- readDeclaration settings.declaration
  authority <- prepare settings dir
  counters <- Api.newCounters
  let publish runs failed elapsed success = forM_ settings.metrics $ \file -> do
        result <- trySync (report file counters runs failed elapsed success)
        either (logLine . describe) pure result
      loop runs previous success retry =
        authority >>= \case
          Nothing -> do
            when (isJust previous) $ publish runs False 0 success
            threadDelay 2000000
            loop runs Nothing success 5
          Just guardWrite -> do
            start <- getMonotonicTime
            result <- trySync (apply desired settings.url dir counters guardWrite)
            elapsed <- subtract start <$> getMonotonicTime
            now <- floor <$> getPOSIXTime
            let failure = either (Just . describe) (const Nothing) result
                message = maybe "NATS resources reconciled" id failure
                lastSuccess = if isJust failure then success else now
                delay = if isJust failure then min settings.interval retry else settings.interval
            when (previous /= Just message) $ logLine message
            publish (runs + 1) (isJust failure) elapsed lastSuccess
            threadDelay (1000000 * delay)
            loop (runs + 1) (Just message) lastSuccess (if isJust failure then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

readDeclaration :: FilePath -> IO Declaration
readDeclaration path = either fail pure =<< eitherDecodeFileStrict' path

main :: IO ()
main =
  getArgs >>= \case
    ["--check", file] -> void (readDeclaration file)
    [path, dir] -> do
      settings <- either fail pure =<< eitherDecodeFileStrict' path
      run settings dir
    _ -> fail "usage: idr-nats-provision SETTINGS CREDENTIALS_DIRECTORY | --check DECLARATION"
