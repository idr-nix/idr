module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Either (isLeft)
import Data.IORef (newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors, tryChild)
import Network.HTTP.Client qualified as Http
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))
import Zones qualified

data Authority = Local | Mesh FilePath FilePath [FilePath] FilePath FilePath

data Settings = Settings
  { declaration :: FilePath,
    address :: String,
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
        | input == file -> pure (Mesh path cmd args current mine)
      _ -> fail "Invalid PowerDNS mesh authority"
    Settings file <$> o .: "address" <*> o .: "port" <*> o .: "interval" <*> o .:? "metrics" <*> pure authority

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

-- Run the mesh checker once per pass, and reuse the result for writes
-- only while both generations are unchanged, fresh and leased.
writer :: Authority -> IO (Maybe (IO ()))
writer Local = pure (Just (pure ()))
writer (Mesh lease cmd args current mine) = do
  owner <- held lease
  if not owner
    then pure Nothing
    else do
      let snapshot = (,) <$> readOptionalFile current <*> readOptionalFile mine
          fresh = do
            raw <- readOptionalFile (takeDirectory (takeDirectory current) </> ".fresh.json")
            pure (isJust (raw >>= decodeStrict' >>= parseMaybe thisVersion))
      original <- snapshot
      (status, _, _) <- tryChild cmd args ""
      case original of
        (Just _, Just _) | status == ExitSuccess ->
          pure $ Just $ do
            valid <- and <$> sequence [fresh, (== original) <$> snapshot, fresh, held lease]
            unless valid (fail "PowerDNS provisioner lost its lease or declaration")
        _ -> pure Nothing

run :: Settings -> FilePath -> IO ()
run settings credential = do
  limitDescriptors
  desired <- Zones.readDeclaration settings.declaration
  key <- BS.dropWhileEnd (`elem` ['\n', '\r']) <$> BS.readFile credential
  when (BS.null key || BS.any (`elem` ['\r', '\n']) key) (fail "Invalid PowerDNS API key")
  let host = if settings.address == "::1" then "[::1]" else settings.address
  url <- Http.parseRequest ("http://" <> host <> ":" <> show settings.port)
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings)
  let base = url {Http.requestHeaders = [("X-API-Key", key)]}
  requests <- newIORef 0
  writes <- newIORef 0
  let publish runs failed elapsed success drift = forM_ settings.metrics $ \file -> do
        result <- trySync $ do
          cpu <- getCPUTime
          count <- readIORef requests
          changes <- readIORef writes
          let row name value = "idr_pdns_provision_" <> name <> " " <> show value
              metrics =
                [ row "reconciliations_total" runs,
                  row "requests_total" count,
                  row "writes_total" changes,
                  row "failed" (fromEnum failed),
                  row "duration_seconds" elapsed,
                  row "last_success_timestamp_seconds" success,
                  row "cpu_seconds_total" (fromIntegral cpu / 1e12 :: Double),
                  row "drift" drift,
                  row "zones" (Map.size desired)
                ]
          target <- privateFile file
          write Atomic (Just 0o644) target (BS.pack (unlines metrics))
        either (logLine . describe) pure result
      loop :: Int -> Maybe String -> Integer -> Int -> IO ()
      loop runs previous success retry =
        writer settings.authority >>= \case
          Nothing -> do
            when (isJust previous) $ publish runs False (0 :: Double) success (0 :: Int)
            threadDelay 2000000
            loop runs Nothing success 5
          Just guardWrite -> do
            start <- getMonotonicTime
            result <- trySync (Zones.apply manager base requests writes guardWrite desired)
            elapsed <- subtract start <$> getMonotonicTime
            now <- floor <$> getPOSIXTime
            let failed = isLeft result
                drift = either (const []) id result
                message = case result of
                  Left err -> describe err
                  Right [] -> "PowerDNS zones reconciled"
                  Right xs -> T.unpack (T.intercalate "; " (take 10 xs))
                lastSuccess = if failed then success else now
            when (previous /= Just message) $ logLine message
            publish (runs + 1) failed elapsed lastSuccess (length drift)
            threadDelay (1000000 * if failed then min settings.interval retry else settings.interval)
            loop (runs + 1) (Just message) lastSuccess (if failed then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

main :: IO ()
main =
  getArgs >>= \case
    ["--check", file] -> void (Zones.readDeclaration file)
    [path, key] -> do
      settings <- either fail pure =<< eitherDecodeFileStrict' path
      run settings key
    _ -> fail "usage: idr-pdns-provision SETTINGS KEY | --check DECLARATION"
