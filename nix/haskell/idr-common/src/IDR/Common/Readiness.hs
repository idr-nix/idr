{-# LANGUAGE OverloadedStrings #-}

-- The local, short-lived observation made inside a workload's own unit.
-- Readers obtain the invocation from systemd. A restarted program cannot
-- inherit a good result from its previous invocation, even on the same boot.
module IDR.Common.Readiness
  ( Readiness (..),
    readReadiness,
    rolloutDefinition,
    readReport,
    writeReport,
    reportPath,
    bootSeconds,
    freshSeconds,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, onException)
import Control.Monad (guard, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (FromJSON (..), ToJSON (..), decodeStrict', encode, object, withObject, (.:), (.:?), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (trySync)
import System.Clock (Clock (Boottime), getTime, sec)
import System.FilePath (takeFileName, (</>))
import System.IO (SeekMode (AbsoluteSeek), hClose, hSeek)
import System.Posix.Files (fileOwner, getFdStatus, isRegularFile, setFdSize)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags, fdSeek, fdToHandle, fdWriteBuf, openFd)
import System.Posix.Types (Fd)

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

-- Who wrote a report, which tells how to read it.
data Writer
  = -- The launcher, through the descriptor that systemd opens for it on the
    -- file that root made. It rewrites the file in place, so a read can
    -- overlap a write and see parts of two reports.
    Launcher
  | -- A launcher that wrote into a directory of the workload's own, which
    -- replaced the file whole. A workload that started before the mesh owned
    -- the file keeps it until it restarts.
    Legacy

-- The report ends with the SHA-256 of its JSON without that last field, by
-- which a reader tells a whole report from parts of two.
seal :: Readiness -> BS.ByteString
seal report = BS.init body <> sealPrefix <> digestOf body <> "\"}"
  where
    body = BL.toStrict (encode report)

unseal :: BS.ByteString -> Maybe BS.ByteString
unseal bytes = do
  let (front, back) = BS.splitAt (BS.length bytes - sealLength) bytes
  sealed <- BS.stripPrefix sealPrefix back >>= BS.stripSuffix "\"}"
  let body = front <> "}"
  guard (not (BS.null front) && sealed == digestOf body)
  pure body

sealPrefix :: BS.ByteString
sealPrefix = ",\"sha256\":\""

sealLength :: Int
sealLength = BS.length sealPrefix + 64 + 2

digestOf :: BS.ByteString -> BS.ByteString
digestOf body = BC.pack (show (hash body :: Digest SHA256))

-- Rewrites the report through the launcher's descriptor.
writeReport :: Fd -> Readiness -> IO ()
writeReport fd report = do
  let bytes = seal report
  _ <- fdSeek fd AbsoluteSeek 0
  BS.useAsCStringLen bytes $ \(start, size) -> writeAll (castPtr start) size
  setFdSize fd (fromIntegral (BS.length bytes))
  where
    writeAll :: Ptr a -> Int -> IO ()
    writeAll at remaining = when (remaining > 0) $ do
      written <- fromIntegral <$> fdWriteBuf fd (castPtr at) (fromIntegral remaining)
      writeAll (at `plusPtr` written) (remaining - written)

-- The report's directory belongs to root. Its readers read only a bounded
-- regular file, opening it without following links or waiting on a FIFO, and
-- read again shortly when a read overlapped a write.
readReport :: FilePath -> Text -> IO (Maybe Readiness)
readReport file expected = do
  result <- trySync (bracket open (hClose . snd) (\(writer, h) -> attempt writer h (3 :: Int)))
  now <- bootSeconds
  pure $ do
    report <- either (const Nothing) id result
    guard (not (T.null expected) && invocation report == expected)
    guard (now < validUntil report && validUntil report <= now + freshSeconds)
    pure report
  where
    attempt writer h tries = do
      hSeek h AbsoluteSeek 0
      bytes <- BS.hGet h 65537
      case guard (BS.length bytes <= 65536) >> decoded writer bytes of
        Nothing | tries > 1 -> threadDelay 2000 >> attempt writer h (tries - 1)
        found -> pure found
    decoded Launcher bytes = unseal bytes >>= decodeStrict'
    decoded Legacy bytes = decodeStrict' bytes
    open = do
      fd <- openFd file ReadOnly defaultFileFlags {cloexec = True, nofollow = True, nonBlock = True}
      ( do
          status <- getFdStatus fd
          unless (isRegularFile status) (fail "Expected a regular readiness report")
          let writer = if fileOwner status == 0 then Launcher else Legacy
          (writer,) <$> fdToHandle fd
        )
        `onException` closeFd fd
