{-# LANGUAGE DeriveAnyClass #-}

module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Exception (catch)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (parseEither, parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.IORef
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors, tryChild)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (hContentType, statusCode)
import Resources
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Settings = Settings
  { declaration :: FilePath,
    url :: String,
    username :: Text,
    token :: FilePath,
    interval :: Int,
    metrics :: Maybe FilePath,
    check :: [String]
  }
  deriving (Generic, FromJSON)

-- Only the active candidate runs this process. Authorization lasts for
-- one pass, as long as both generations still match the initial check.
authority :: [String] -> IO (Maybe (IO ()))
authority [] = pure (Just (pure ()))
authority (cmd : args@["check", _, current, local]) = do
  let snapshot = (,) <$> readOptionalFile current <*> readOptionalFile local
      fresh = do
        marker <- readOptionalFile (takeDirectory (takeDirectory current) </> ".fresh.json")
        pure (isJust (marker >>= decodeStrict' >>= parseMaybe thisVersion))
  original <- snapshot
  (status, _, _) <- tryChild cmd args ""
  case original of
    (Just _, Just _) | status == ExitSuccess -> pure $ Just $ do
      valid <- and <$> sequence [fresh, (== original) <$> snapshot, fresh]
      unless valid (fail "listmonk declaration changed")
    _ -> pure Nothing
authority _ = fail "Invalid listmonk declaration check"

data Counts = Counts {requests :: IORef Int, writes :: IORef Int}

apply :: Settings -> Http.Manager -> Counts -> Declaration -> IO () -> IO ()
apply settings manager counts desired guardWrite = do
  key <- BS.dropWhileEnd (`elem` ['\r', '\n']) <$> BS.readFile settings.token
  when (BS.null key || BS.any (`elem` ['\r', '\n']) key) $ fail "Invalid listmonk API token"
  base <- Http.applyBasicAuth (encodeUtf8 settings.username) key <$> Http.parseRequest settings.url
  let call :: String -> Http.Request -> IO Value
      call path request = do
        modifyIORef' counts.requests (+ 1)
        -- Neither request exceptions nor error responses are safe to log.
        let label = "listmonk " <> BS.unpack (Http.method request) <> " " <> path
        res <- catch (Http.httpLbs request {Http.path = "/api" <> BS.pack path, Http.redirectCount = 0} manager) $
          \(_ :: Http.HttpException) -> fail (label <> " failed")
        let status = statusCode (Http.responseStatus res)
        unless (status == 200) (fail (label <> " returned HTTP " <> show status))
        either
          (const (fail ("Incomplete response from " <> label)))
          pure
          (eitherDecode (Http.responseBody res) >>= parseEither (withObject "response" (.: "data")))
  lists <-
    if needsLists desired
      then do
        profile <- call "/profile" base
        response <- call "/lists" (Http.setQueryString [("minimal", Just "true")] base)
        either fail pure (parseEither (inventory profile) response)
      else pure []
  templates <- if needsTemplates desired then call "/templates" base >>= either fail pure . parseEither parseJSON else pure []
  actions <- either fail pure (parseEither (plan desired lists) templates)
  forM_ actions $ \change -> do
    let (method, path) = case change.number of
          Just n -> ("PUT", change.path <> "/" <> show n)
          Nothing -> ("POST", change.path)
    guardWrite
    modifyIORef' counts.writes (+ 1)
    void $
      call
        path
        base
          { Http.method = method,
            Http.requestHeaders = (hContentType, "application/json") : Http.requestHeaders base,
            Http.requestBody = Http.RequestBodyLBS (encode change.body)
          }

report :: Settings -> Counts -> Int -> Bool -> Double -> Integer -> IO ()
report settings counts runs failed elapsed success = forM_ settings.metrics $ \path -> do
  cpu <- getCPUTime
  requests <- readIORef counts.requests
  writes <- readIORef counts.writes
  let row name value = "idr_listmonk_provision_" <> name <> " " <> show value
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

readDeclaration :: FilePath -> IO Declaration
readDeclaration file = either fail pure =<< eitherDecodeFileStrict' file

run :: Settings -> IO ()
run settings = do
  limitDescriptors
  desired <- readDeclaration settings.declaration
  -- POST is not idempotent. Re-read the inventory after any failure before
  -- trying to create another object; names are not unique in listmonk.
  manager <-
    Http.newManager $
      Http.managerSetProxy
        Http.noProxy
        Http.defaultManagerSettings {Http.managerRetryableException = const False}
  counts <- Counts <$> newIORef 0 <*> newIORef 0
  let loop runs previous success retry = do
        authority settings.check >>= \case
          Nothing -> threadDelay 3000000 >> loop runs Nothing success 5
          Just guardWrite -> do
            start <- getMonotonicTime
            result <- trySync (apply settings manager counts desired guardWrite)
            elapsed <- subtract start <$> getMonotonicTime
            now <- floor <$> getPOSIXTime
            let failure = either (Just . describe) (const Nothing) result
                message = maybe "listmonk resources reconciled" id failure
                lastSuccess = if isJust failure then success else now
                delay = if isJust failure then min settings.interval retry else settings.interval
            when (previous /= Just message) $ logLine message
            written <- trySync (report settings counts (runs + 1) (isJust failure) elapsed lastSuccess)
            either (logLine . describe) pure written
            threadDelay (1000000 * delay)
            loop (runs + 1) (Just message) lastSuccess (if isJust failure then min settings.interval (retry * 2) else 5)
  loop 0 Nothing 0 5

main :: IO ()
main =
  getArgs >>= \case
    ["--check", file] -> void (readDeclaration file)
    [path] -> either fail run =<< eitherDecodeFileStrict' path
    _ -> fail "usage: idr-listmonk-provision SETTINGS | --check DECLARATION"
