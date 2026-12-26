-- A LiveKit JWT identifies exactly one secret by issuer. A retained
-- secret must keep the issuer under which its tokens were signed.
module IDR.LiveKit.Keys (generate, candidates, readKeys, SigningKey (..), probeToken) where

import Control.Monad (forM, unless)
import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.MeshValue (thisVersion)
import IDR.LiveKit.Token (signToken)
import System.Environment (getEnv)

data SigningKey = SigningKey {issuer :: Text, secret :: Text}
  deriving (Eq)

instance FromJSON SigningKey where
  parseJSON = withObject "LiveKit signing key" $ \o ->
    thisVersion o >> SigningKey <$> o .: "api_key" <*> o .: "api_secret"

instance ToJSON SigningKey where
  toJSON k = object ["version" .= (1 :: Int), "api_key" .= k.issuer, "api_secret" .= k.secret]

key :: Text -> Text -> SigningKey
key name secret =
  let fingerprint = hmac (TE.encodeUtf8 secret) (TE.encodeUtf8 ("idr.livekit\0" <> name)) :: HMAC SHA256
   in SigningKey (name <> "-" <> T.take 32 (T.pack (show (hmacGetDigest fingerprint)))) secret

fromEnvironment :: Text -> String -> IO SigningKey
fromEnvironment name variable = do
  raw <- T.pack <$> getEnv variable
  let secret = T.dropWhileEnd (\c -> c == '\r' || c == '\n') raw
  unless (BS.length (TE.encodeUtf8 secret) >= 32) $ fail ("LiveKit API secret of " ++ T.unpack name ++ " requires at least 32 bytes")
  pure (key name secret)

candidates :: String -> IO ()
candidates name = do
  current <- fromEnvironment (T.pack name) "CURRENT"
  previous <- fromEnvironment (T.pack name) "PREVIOUS"
  BL.putStr (encode (object ["version" .= (1 :: Int), "current" .= current, "previous" .= previous]))

readKeys :: FilePath -> IO (Map Text SigningKey)
readKeys file = do
  let parse = withObject "LiveKit target keys" $ \o -> thisVersion o >> o .: "secrets"
  raw <- decodeFileStrict' file
  maybe (fail "Invalid LiveKit target keys") (pure . Map.mapWithKey key) (raw >>= parseMaybe parse)

generate :: Bool -> FilePath -> IO ()
generate withPrevious file = do
  let parse = withObject "LiveKit declaration" $ \o -> thisVersion o >> o .: "names"
  raw <- decodeFileStrict' file
  names <- maybe (fail "Invalid LiveKit declaration") pure (raw >>= parseMaybe parse)
  let indexed = zip names (map show [0 :: Int ..])
  current <- forM indexed $ \(name, suffix) -> fromEnvironment name ("CURRENT" ++ suffix)
  if withPrevious
    then do
      previous <- forM indexed $ \(name, suffix) -> fromEnvironment name ("PREVIOUS" ++ suffix)
      BL.putStr (encode (Map.fromList [(k.issuer, k.secret) | k <- current ++ previous]))
    else BL.putStr (encode (object ["version" .= (1 :: Int), "secrets" .= Map.fromList (zip names (map secret current))]))

-- ListRooms only reads. A probe must work even with auto_create disabled.
probeToken :: SigningKey -> IO ByteString
probeToken k = signToken k.issuer k.secret ["video" .= object ["roomList" .= True]]
