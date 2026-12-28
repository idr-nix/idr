{-# LANGUAGE DeriveAnyClass #-}

module Main (main) where

import Api qualified
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, when)
import Data.Aeson (FromJSON, decodeStrict', eitherDecodeFileStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Maybe (isJust)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors, tryChild)
import Policies qualified
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Settings = Settings
  { declaration :: FilePath,
    key :: FilePath,
    port :: Int,
    prefix :: String,
    interval :: Int,
    metrics :: Maybe FilePath,
    check :: [String]
  }
  deriving (Generic, FromJSON)

-- Only the singleton owner runs this service. Reuse its authority within
-- one pass while the shared generation is unchanged and fresh.
authority :: [String] -> IO (IO ())
authority [] = pure (pure ())
authority (cmd : args@["check", _, current, _]) = do
  let fresh = do
        marker <- readOptionalFile (takeDirectory (takeDirectory current) </> ".fresh.json")
        pure (isJust (marker >>= decodeStrict' >>= parseMaybe thisVersion))
  original <- readOptionalFile current
  (status, _, _) <- tryChild cmd args ""
  unless (isJust original && status == ExitSuccess) $
    fail "Waiting for the current GoAlert declaration"
  pure $ do
    valid <- and <$> sequence [fresh, (== original) <$> readOptionalFile current, fresh]
    unless valid (fail "GoAlert declaration changed")
authority _ = fail "Invalid GoAlert declaration check"

report :: Settings -> Api.Api -> Int -> Bool -> Double -> Integer -> IO ()
report settings api runs failed elapsed success = forM_ settings.metrics $ \path -> do
  cpu <- getCPUTime
  (requests, writes) <- Api.counts api
  let row name value = "idr_goalert_provision_" <> name <> " " <> show value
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

run :: Settings -> IO ()
run settings = do
  limitDescriptors
  desired <- either (const (fail "Invalid GoAlert declaration")) pure =<< eitherDecodeFileStrict' settings.declaration
  api <- Api.connect settings.port settings.prefix settings.key
  let loop runs previous success retry = do
        start <- getMonotonicTime
        result <- trySync $ do
          guardWrite <- authority settings.check
          Policies.apply api guardWrite desired
        elapsed <- subtract start <$> getMonotonicTime
        now <- floor <$> getPOSIXTime
        let failure = either (Just . describe) (const Nothing) result
            message = maybe "GoAlert resources reconciled" id failure
            lastSuccess = if isJust failure then success else now
            delay = if isJust failure then min settings.interval retry else settings.interval
        when (previous /= Just message) $ logLine message
        written <- trySync (report settings api (runs + 1) (isJust failure) elapsed lastSuccess)
        either (logLine . describe) pure written
        threadDelay (1000000 * delay)
        loop (runs + 1) (Just message) lastSuccess (if isJust failure then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

main :: IO ()
main =
  getArgs >>= \case
    [path] -> either fail run =<< eitherDecodeFileStrict' path
    _ -> fail "usage: idr-goalert-provision SETTINGS"
