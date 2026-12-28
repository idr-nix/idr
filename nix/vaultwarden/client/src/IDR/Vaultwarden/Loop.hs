{-# LANGUAGE DeriveAnyClass #-}

-- The passes of a reconciler. On the mesh one instance works at a time, the
-- holder of the lease of the newest declaration.
module IDR.Vaultwarden.Loop (Settings (..), Mesh (..), Outcome (..), isolate, run) where

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Control.Monad (unless)
import Data.Aeson (FromJSON, decodeStrict', withObject, (.:))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.Foldable (for_)
import Data.List (intercalate)
import Data.Maybe (isJust, isNothing)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (tryChild)
import IDR.Vaultwarden.Api (Counts (..), Failure (Stopped), readCounts)
import IDR.Vaultwarden.Api qualified as Api
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))
import System.Posix.Process (ProcessTimes (..), getProcessTimes)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)

data Mesh = Mesh {lease :: FilePath, check :: [String]}
  deriving (Generic, FromJSON)

data Settings = Settings
  { controller :: String,
    interval :: Int,
    metrics :: Maybe FilePath,
    mesh :: Maybe Mesh
  }
  deriving (Generic, FromJSON)

-- One organization or publication after a pass. Notes say what a person has
-- to do, and gauges count it.
data Outcome = Outcome
  { name :: String,
    problem :: Maybe String,
    notes :: [String],
    gauges :: [(String, Int)]
  }

-- A failure of one does not hold up the others. Vaultwarden gives the same
-- answer for an organization that the account may not read and for a database
-- that is down.
isolate :: String -> IO Outcome -> IO Outcome
isolate name action = either (\failure -> Outcome name (Just (describe failure)) [] []) id <$> trySync action

leaseHeld :: Mesh -> IO Bool
leaseHeld mesh = do
  now <- getPOSIXTime
  raw <- readOptionalFile mesh.lease
  let leased = withObject "lease" $ \o -> do
        thisVersion o
        held <- o .: "held"
        end <- o .: "until"
        pure (held && fromIntegral (end :: Integer) > now)
  pure ((raw >>= decodeStrict' >>= parseMaybe leased) == Just True)

-- The declaration checker runs once in a pass. Every write then requires the
-- very declaration that it approved, a fresh view of the mesh and the lease.
authority :: Maybe Mesh -> IO (Maybe (IO ()))
authority Nothing = pure (Just (pure ()))
authority (Just mesh) =
  leaseHeld mesh >>= \case
    False -> pure Nothing
    True -> case mesh.check of
      program : args@["check", _, declaration, _] -> do
        approved <- readOptionalFile declaration
        (code, _, _) <- tryChild program args ""
        let guardWrite = do
              current <- readOptionalFile declaration
              marker <- readOptionalFile (takeDirectory (takeDirectory declaration) </> ".fresh.json")
              held <- leaseHeld mesh
              let fresh = isJust (marker >>= decodeStrict' >>= parseMaybe thisVersion)
              unless (held && fresh && current == approved) (throwIO (Stopped "Another instance took over"))
        pure (if isJust approved && code == ExitSuccess then Just guardWrite else Nothing)
      _ -> throwIO (Stopped "Invalid mesh declaration check")

data Totals = Totals {passes :: Int, success :: Integer}

report :: String -> Settings -> Api.Api -> Totals -> Double -> [Outcome] -> IO ()
report command settings api totals elapsed outcomes = for_ settings.metrics $ \path -> do
  counts <- readCounts api
  times <- getProcessTimes
  ticks <- getSysVar ClockTick
  let cpu = fromIntegral (fromEnum (sum [f times | f <- [userTime, systemTime, childUserTime, childSystemTime]])) / fromIntegral ticks
      row metric labels value =
        "idr_vaultwarden_" ++ command ++ "_" ++ metric ++ "{" ++ intercalate "," [k ++ "=" ++ show v | (k, v) <- ("controller", settings.controller) : labels] ++ "} " ++ value
      total metric value = row metric [] value
      rows =
        [ total "passes_total" (show totals.passes),
          total "requests_total" (show counts.requests),
          total "writes_total" (show counts.writes),
          total "sessions_total" (show counts.sessions),
          total "duration_seconds" (show elapsed),
          total "cpu_seconds_total" (show (cpu :: Double)),
          total "last_success_timestamp_seconds" (show totals.success)
        ]
          ++ concat
            [ row "failed" [("name", outcome.name)] (show (fromEnum (isJust outcome.problem)))
                : [row "members" [("name", outcome.name), ("state", state)] (show value) | (state, value) <- outcome.gauges]
            | outcome <- outcomes
            ]
  file <- privateFile path
  write Atomic (Just 0o644) file (BS.pack (unlines rows))

run :: String -> Settings -> Api.Api -> [String] -> (IO () -> IO [Outcome]) -> IO ()
run command settings api names pass = loop (Totals 0 0) Nothing 5
  where
    publish totals elapsed outcomes =
      trySync (report command settings api totals elapsed outcomes) >>= either (logLine . describe) pure
    loop totals previous retry =
      trySync (authority settings.mesh) >>= \case
        Right (Just guardWrite) -> work guardWrite totals previous retry
        waiting -> do
          let message = either describe (const "Another instance is in charge") waiting
          unless (previous == Just [message]) $ do
            logLine message
            publish totals 0 []
          threadDelay 2000000
          loop totals (Just [message]) 5
    work guardWrite totals previous retry = do
      start <- getMonotonicTime
      result <- trySync (pass guardWrite)
      elapsed <- subtract start <$> getMonotonicTime
      now <- floor <$> getPOSIXTime
      let outcomes = case result of
            Right found -> found
            Left err -> [Outcome name (Just (describe err)) [] [] | name <- names]
          failed = not (all (isNothing . (.problem)) outcomes)
          messages = [o.name ++ ": " ++ m | o <- outcomes, m <- if null o.problem && null o.notes then ["reconciled"] else maybe [] pure o.problem ++ o.notes]
          reached = Totals (totals.passes + 1) (if failed then totals.success else now)
          delay = if failed then min settings.interval retry else settings.interval
      unless (previous == Just messages) (mapM_ logLine messages)
      publish reached elapsed outcomes
      threadDelay (delay * 1000000)
      loop reached (Just messages) (if failed then min settings.interval (retry * 2) else 5)
