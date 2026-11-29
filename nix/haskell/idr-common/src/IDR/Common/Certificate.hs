{-# LANGUAGE OverloadedStrings #-}

-- X.509 certificates as idr's programs exchange them, in PEM, and their
-- identity: the SHA-256 fingerprint of their DER.
module IDR.Common.Certificate
  ( Certificate,
    parsePem,
    pem,
    listed,
    Fingerprint,
    fingerprint,
    fingerprintText,
    parseFingerprint,
  )
where

import Control.Exception (evaluate)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (FromJSON (..), ToJSON (..), Value (String), withObject, withText, (.:))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.Char (isDigit, isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.X509 qualified as X509
import IDR.Common.Log (trySync)
import System.IO.Unsafe (unsafePerformIO)

-- DER that parses as an X.509 certificate.
newtype Certificate = Certificate ByteString
  deriving (Eq, Ord)

-- Exactly one PEM certificate, surrounding whitespace aside.
parsePem :: Text -> Either String Certificate
parsePem raw = do
  body <- maybe (Left "not one PEM certificate") Right (T.stripPrefix begin (T.strip raw) >>= T.stripSuffix end)
  der <- either (const (Left "invalid base64 in a PEM certificate")) Right (B64.decode (T.encodeUtf8 (T.filter (not . isSpace) body)))
  if exact der then Right (Certificate der) else Left "not exactly one X.509 certificate"

-- The DER is one X.509 certificate and nothing more. The decoder ignores what
-- follows the first object, so its header must cover all of it; and the
-- decoder can throw on some malformed input rather than return an error,
-- which counts as no certificate too.
exact :: ByteString -> Bool
exact der = sequenceLength der == Just (BS.length der) && unsafePerformIO (either (const False) id <$> trySync decodes)
  where
    -- A cancellation still cancels.
    decodes = evaluate (either (const False) (const True) (X509.decodeSignedCertificate der))
{-# NOINLINE exact #-}

-- The length of the DER sequence at the start, from its tag and definite
-- length.
sequenceLength :: ByteString -> Maybe Int
sequenceLength der = case BS.unpack (BS.take 2 der) of
  [0x30, short] | short < 0x80 -> Just (2 + fromIntegral short)
  [0x30, long]
    | long > 0x80 && n <= 4 && BS.length size == n ->
        Just (2 + n + foldl (\total byte -> total * 256 + fromIntegral byte) 0 (BS.unpack size))
    where
      n = fromIntegral (long - 0x80)
      size = BS.take n (BS.drop 2 der)
  _ -> Nothing

-- Written anew from the DER, in lines of 64 characters, with a final newline.
pem :: Certificate -> Text
pem (Certificate der) = T.unlines ([begin] ++ T.chunksOf 64 (T.decodeUtf8 (B64.encode der)) ++ [end])

begin, end :: Text
begin = "-----BEGIN CERTIFICATE-----"
end = "-----END CERTIFICATE-----"

-- The certificates in a value's "certificates" list. A malformed one, which
-- would make TLS libraries reject a whole bundle, is left out.
listed :: Value -> [Certificate]
listed value = [c | String raw <- items, Right c <- [parsePem raw]]
  where
    items = concat (parseMaybe (withObject "value" (.: "certificates")) value :: Maybe [Value])

-- 64 lowercase hexadecimal digits: computed from a certificate, or parsed, as
-- from an instance's report, which only its form is checked for.
newtype Fingerprint = Fingerprint Text
  deriving (Eq, Ord, Show)

fingerprint :: Certificate -> Fingerprint
fingerprint (Certificate der) = Fingerprint (T.pack (show (hash der :: Digest SHA256)))

fingerprintText :: Fingerprint -> Text
fingerprintText (Fingerprint text) = text

parseFingerprint :: Text -> Either String Fingerprint
parseFingerprint text
  | T.length text == 64 && T.all (\c -> isDigit c || (c >= 'a' && c <= 'f')) text = Right (Fingerprint text)
  | otherwise = Left ("not a SHA-256 fingerprint in lowercase hex: " ++ T.unpack text)

instance ToJSON Fingerprint where
  toJSON = toJSON . fingerprintText

instance FromJSON Fingerprint where
  parseJSON = withText "fingerprint" (either fail pure . parseFingerprint)
