{-# LANGUAGE OverloadedStrings #-}

-- What the CA does with OpenSSL. Keys go through standard input, never
-- through arguments; for OpenSSL, a CA's key is in a file of its own only for
-- the time it signs. Root's state holds the CAs' keys between runs.
module IDR.Envoy.CA.OpenSSL
  ( Passphrase,
    passphrase,
    unlock,
    belongs,
    seal,
    newCa,
    Signing,
    withSigning,
    crossSign,
    newLeaf,
    issuedBy,
    validFor,
  )
where

import Control.Exception (finally)
import Crypto.Random (getRandomBytes)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time (UTCTime, addUTCTime, defaultTimeLocale, formatTime, getCurrentTime, nominalDay)
import IDR.Common.Certificate (Certificate, parsePem, pem)
import IDR.Common.File (Durability (Atomic), privateFile, removeIfExists, write)
import IDR.Common.Process (filterBytes)
import Numeric (showHex)
import System.Directory (createDirectory, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)

-- The file of the passphrase as of this run, which a deployment may replace
-- meanwhile.
newtype Passphrase = Passphrase FilePath

passphrase :: FilePath -> Passphrase
passphrase = Passphrase

openssl :: [String] -> ByteString -> IO (ExitCode, ByteString, ByteString)
openssl = filterBytes "openssl"

-- The output of a command that must succeed.
required :: [String] -> ByteString -> IO ByteString
required args input = do
  (status, output, errors) <- openssl args input
  case status of
    ExitSuccess -> pure output
    ExitFailure _ -> fail ("openssl " ++ unwords (take 2 args) ++ ": " ++ BC.unpack (BC.strip errors))

text :: ByteString -> Text
text = T.decodeUtf8

bytes :: Text -> ByteString
bytes = T.encodeUtf8

certificate :: ByteString -> IO Certificate
certificate = either (fail . ("openssl gave no certificate: " ++)) pure . parsePem . text

-- The key that the passphrase opens, if it is an encrypted key it opens.
unlock :: Passphrase -> Text -> IO (Maybe Text)
unlock (Passphrase file) encrypted
  | "-----BEGIN ENCRYPTED PRIVATE KEY-----" `T.isPrefixOf` T.strip encrypted = do
      (status, key, _) <- openssl ["pkey", "-passin", "file:" ++ file] (bytes encrypted)
      pure (if status == ExitSuccess then Just (text key) else Nothing)
  | otherwise = pure Nothing

-- Whether the key is the certificate's.
belongs :: Certificate -> Text -> IO Bool
belongs ca key = do
  (certified, public, _) <- openssl ["x509", "-noout", "-pubkey"] (bytes (pem ca))
  (opened, own, _) <- openssl ["pkey", "-pubout"] (bytes key)
  pure (certified == ExitSuccess && opened == ExitSuccess && BC.strip public == BC.strip own)

-- The key, encrypted with the passphrase.
seal :: Passphrase -> Text -> IO Text
seal (Passphrase file) key =
  text <$> required ["pkcs8", "-topk8", "-v2", "aes-256-cbc", "-iter", "600000", "-passout", "file:" ++ file] (bytes key)

newKey :: IO Text
newKey = text <$> required ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"] ""

-- As openssl takes a time. Certificates start an hour early, for clocks that
-- are behind.
utc :: UTCTime -> String
utc = formatTime defaultTimeLocale "%Y%m%d%H%M%SZ"

started :: IO UTCTime
started = addUTCTime (-3600) <$> getCurrentTime

serial :: IO String
serial = do
  random <- getRandomBytes 16 :: IO ByteString
  pure ("0x" ++ concatMap (\b -> (if b < 16 then ('0' :) else id) (showHex b "")) (BS.unpack random))

caExtensions :: [String]
caExtensions = ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign"]

-- RFC 5280 section 4.1.2.5 uses this end date for indefinite validity.
caValidity :: UTCTime -> [String]
caValidity start = ["-not_before", utc start, "-not_after", "99991231235959Z"]

-- A new CA, named after the unit and its time.
newCa :: Text -> IO (Certificate, Text)
newCa unit = do
  key <- newKey
  start <- started
  let time = formatTime defaultTimeLocale "%Y%m%d%H%M%S" start
      -- A common name has at most 64 characters.
      name = if T.length unit <= 46 then T.unpack unit ++ " CA " ++ time else "idr Envoy CA " ++ time
  created <-
    required
      ( ["req", "-x509", "-new", "-key", "/dev/stdin", "-subj", "/CN=" ++ name]
          ++ caValidity start
          ++ concatMap (\e -> ["-addext", e]) caExtensions
      )
      (bytes key)
  (,key) <$> certificate created

-- A CA's certificate and key, in files of a private directory while it signs.
newtype Signing = Signing FilePath

withSigning :: FilePath -> (Certificate, Text) -> (Signing -> IO a) -> IO a
withSigning directory (ca, key) action = do
  removePathForcibly directory
  createDirectory directory
  setFileMode directory 0o700
  let put name contents = privateFile (directory </> name) >>= \f -> write Atomic (Just 0o600) f (bytes contents)
  (put "ca.pem" (pem ca) >> put "ca.key" key >> action (Signing directory))
    `finally` (removeIfExists (directory </> "ca.key") >> removePathForcibly directory)

signed :: Signing -> [String] -> IO [String]
signed (Signing directory) extensions = do
  let file = directory </> "extensions"
  privateFile file >>= \f -> write Atomic (Just 0o600) f (BC.pack (unlines extensions))
  number <- serial
  pure ["-CA", directory </> "ca.pem", "-CAkey", directory </> "ca.key", "-set_serial", number, "-extfile", file]

-- Applications that still trust only the signing CA can verify the new CA.
crossSign :: Signing -> Certificate -> IO Certificate
crossSign signing ca = do
  start <- started
  options <- signed signing (caExtensions ++ ["subjectKeyIdentifier=hash", "authorityKeyIdentifier=keyid"])
  crossed <-
    required
      (["x509"] ++ options ++ caValidity start)
      (bytes (pem ca))
  certificate crossed

-- A certificate for a domain and its key, valid for a week.
newLeaf :: Signing -> Text -> IO (Certificate, Text)
newLeaf signing domain = do
  key <- newKey
  let subject = if T.length domain <= 64 then "/CN=" ++ T.unpack domain else "/O=idr"
  request <- required ["req", "-new", "-key", "/dev/stdin", "-subj", subject] (bytes key)
  start <- started
  options <-
    signed
      signing
      [ "basicConstraints=critical,CA:FALSE",
        "keyUsage=critical,digitalSignature",
        "extendedKeyUsage=serverAuth",
        "subjectAltName=DNS:" ++ T.unpack domain,
        "subjectKeyIdentifier=hash",
        "authorityKeyIdentifier=keyid"
      ]
  issued <-
    required
      (["x509", "-req"] ++ options ++ ["-not_before", utc start, "-not_after", utc (addUTCTime (7 * nominalDay) start)])
      request
  (,key) <$> certificate issued

-- Whether the signing CA issued the certificate.
issuedBy :: Signing -> Certificate -> IO Bool
issuedBy (Signing directory) leaf = do
  -- Only this CA: not the default trust store, which could hold an older one.
  (status, _, _) <- openssl ["verify", "-trusted", directory </> "ca.pem"] (bytes (pem leaf))
  pure (status == ExitSuccess)

-- Whether the certificate is valid for the given seconds more.
validFor :: Integer -> Certificate -> IO Bool
validFor seconds c = do
  (status, _, _) <- openssl ["x509", "-noout", "-checkend", show seconds] (bytes (pem c))
  pure (status == ExitSuccess)
