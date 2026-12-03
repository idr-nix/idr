{-# LANGUAGE OverloadedStrings #-}

-- The local, short-lived observation made inside a workload's own unit.
-- Readers obtain the invocation from systemd. A restarted program cannot
-- inherit a good result from its previous invocation, even on the same boot.
module IDR.Common.Readiness
  ( Readiness (..),
    readReadiness,
    rolloutDefinition,
    readReport,
    reportPath,
    bootSeconds,
    freshSeconds,
  )
where

import Control.Exception (bracket, onException)
import Control.Monad (guard, unless)
import Data.Aeson (FromJSON (..), ToJSON (..), decodeStrict', object, withObject, (.:), (.:?), (.=))
import Data.ByteString qualified as BS
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (trySync)
import System.Clock (Clock (Boottime), getTime, sec)
import System.FilePath (takeFileName, (</>))
import System.IO (hClose)
import System.Posix.Files (getFdStatus, isRegularFile)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags, fdToHandle, openFd)

data Readiness = Readiness
  { invocation :: Text,
    validUntil :: Int64,
    ready :: Bool,
    checks :: Map Text Text,
    -- The rolling restart definition that the invocation started with.
    definition :: Maybe Text
  }
  deriving (Eq, Show)

instance ToJSON Readiness where
  toJSON r =
    object
      [ "version" .= (1 :: Int),
        "invocation" .= invocation r,
        "validUntil" .= validUntil r,
        "ready" .= ready r,
        "checks" .= checks r,
        "definition" .= definition r
      ]

instance FromJSON Readiness where
  parseJSON = withObject "workload readiness" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "Unknown readiness report version")
    names <- o .: "checks"
    unless (all name (Map.keys names) && all (`elem` ["unknown", "pass", "fail"]) (Map.elems names)) $
      fail "Malformed check result"
    -- What the workload reports of itself goes into metrics labels.
    Readiness <$> o .: "invocation" <*> o .: "validUntil" <*> o .: "ready" <*> pure names <*> ((>>= digest) <$> o .:? "definition")
    where
      name n = not (T.null n) && T.length n <= 64 && T.all (\c -> c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') n

-- The digest of the definition that a rolling restart gave an invocation as
-- its credential, from the invocation's credentials directory.
rolloutDefinition :: FilePath -> IO (Maybe Text)
rolloutDefinition credentials = do
  found <- trySync (readOptionalFile (credentials </> "idr-mesh-roll"))
  pure (either (const Nothing) id found >>= either (const Nothing) (digest . T.strip) . TE.decodeUtf8')

-- A definition is a SHA-256 digest in lowercase hexadecimal.
digest :: Text -> Maybe Text
digest d = d <$ guard (T.length d == 64 && T.all (\c -> c >= '0' && c <= '9' || c >= 'a' && c <= 'f') d)

bootSeconds :: IO Int64
bootSeconds = sec <$> getTime Boottime

-- The reporter renews its observation each second independently of individual
-- probe intervals. CLOCK_BOOTTIME includes suspend and cannot jump with NTP.
freshSeconds :: Int64
freshSeconds = 5

reportPath :: String -> FilePath
reportPath unit = "/run/idr-mesh-readiness" </> unit </> "status.json"

readReadiness :: String -> Text -> IO (Maybe Readiness)
readReadiness unit expected
  | takeFileName unit == unit && unit `notElem` ["", ".", ".."] = readReport (reportPath unit) expected
  | otherwise = pure Nothing

-- The report's directory belongs to the workload. Its privileged readers
-- read only a bounded regular file, opening it without following links or
-- waiting on a FIFO. Only the root-owned parent can replace the
-- per-unit directory itself.
readReport :: FilePath -> Text -> IO (Maybe Readiness)
readReport file expected = do
  result <- trySync (bracket open hClose (\h -> BS.hGet h 65537))
  now <- bootSeconds
  pure $ do
    bytes <- either (const Nothing) Just result
    guard (BS.length bytes <= 65536)
    report <- decodeStrict' bytes
    guard (not (T.null expected) && invocation report == expected)
    guard (now < validUntil report && validUntil report <= now + freshSeconds)
    pure report
  where
    open = do
      fd <- openFd file ReadOnly defaultFileFlags {cloexec = True, nofollow = True, nonBlock = True}
      ( do
          status <- getFdStatus fd
          unless (isRegularFile status) (fail "Expected a regular readiness report")
          fdToHandle fd
        )
        `onException` closeFd fd
