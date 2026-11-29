-- The signing keys of OpenID providers.
module IDR.Sip.Supervisor.Oidc
  ( SigningKey (..),
    oidcKeys,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), Value (..), eitherDecode', object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Base64.URL qualified as Url
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (logLine)
import IDR.Sip.Network (outputOf)
import IDR.Sip.Stored (cached, store)
import IDR.Sip.Supervisor.Base
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

data SigningKey = SigningKey {kid :: Text, alg :: Text, pem :: Text}

instance FromJSON SigningKey where
  parseJSON = withObject "key" $ \o -> SigningKey <$> o .: "kid" <*> o .: "alg" <*> o .: "pem"

instance ToJSON SigningKey where
  toJSON found = object ["kid" .= kid found, "alg" .= alg found, "pem" .= pem found]

-- When the keys were read, when reading them last failed, and the keys.
data Cached = Cached Integer Integer [SigningKey]

instance FromJSON Cached where
  parseJSON = withObject "cached keys" $ \o -> Cached <$> o .: "time" <*> o .:? "failed" .!= 0 <*> o .: "keys"

instance ToJSON Cached where
  toJSON (Cached time failed keys) = object ["time" .= time, "failed" .= failed, "keys" .= keys]

-- DER, for public keys.
der :: ByteString -> ByteString -> ByteString
der tag content = tag <> size <> content
  where
    count = BS.length content
    size
      | count < 128 = BS.singleton (fromIntegral count)
      | count < 256 = BS.pack [0x81, fromIntegral count]
      | otherwise = BS.pack [0x82, fromIntegral (count `div` 256), fromIntegral (count `mod` 256)]

derInteger :: ByteString -> ByteString
derInteger value = der "\x02" (if maybe False ((>= 128) . fst) (BS.uncons value) then BS.cons 0 value else value)

-- A JSON Web Key, RSA or EC P-256, with its ID and algorithm, as a PEM public
-- key: no key for other types, and for keys that do not sign; nothing at all
-- for one that names no type or cannot be read.
signingKey :: Value -> Maybe (Maybe SigningKey)
signingKey = parseMaybe . withObject "JSON Web Key" $ \o -> do
  use <- o .:? "use" :: Parser (Maybe Value)
  -- A key that does not sign is read no further: it may say anything.
  if use `notElem` [Nothing, Just (String "sig")]
    then pure Nothing
    else do
      kind <- o .: "kty" :: Parser Text
      curve <- o .:? "crv" :: Parser (Maybe Value)
      let part name = o .: name >>= either fail pure . Url.decodeUnpadded . TE.encodeUtf8
          described info = do
            named <- o .:? "kid" .!= ""
            algorithm <- o .:? "alg" .!= (if kind == "EC" then "ES256" else "RS256")
            pure (Just (SigningKey named algorithm (T.unlines (["-----BEGIN PUBLIC KEY-----"] ++ T.chunksOf 64 (TE.decodeUtf8 (Base64.encode info)) ++ ["-----END PUBLIC KEY-----"]))))
      case (kind, curve) of
        ("RSA", _) -> do
          rsa <- (\n e -> der "\x30" (derInteger n <> derInteger e)) <$> part "n" <*> part "e"
          described (der "\x30" ("\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01\x05\x00" <> der "\x03" (BS.cons 0 rsa)))
        ("EC", Just (String "P-256")) -> ((\x y -> "\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x42\x00\x04" <> x <> y) <$> part "x" <*> part "y") >>= described
        _ -> pure Nothing

-- A document over HTTPS, without a proxy or a redirect, within five seconds,
-- its lookup included: by curl, which the time ends, as a lookup in this
-- process could not be.
fetch :: Text -> IO (Maybe BL.ByteString)
fetch url = do
  (status, document) <- outputOf "curl" ["--silent", "--fail", "--proto", "=https", "--max-time", "5", "--noproxy", "*", T.unpack url]
  pure (if status == ExitSuccess then Just (BL.fromStrict document) else Nothing)

data Discovery = Discovery Text Text

instance FromJSON Discovery where
  parseJSON = withObject "discovery document" $ \o -> Discovery <$> o .: "issuer" <*> o .: "jwks_uri"

newtype Jwks = Jwks [Value]

instance FromJSON Jwks where
  parseJSON = withObject "key set" $ \o -> Jwks <$> o .: "keys"

-- The signing keys of an OpenID provider, from its discovery document: read
-- again every five minutes, and kept when that fails.
oidcKeys :: Paths -> Text -> IO [SigningKey]
oidcKeys at issuer = do
  let cache = runtime at </> "oidc" </> (T.unpack (T.take 16 (sha256 (TE.encodeUtf8 issuer))) ++ ".json")
  createDirectoryIfMissing True (runtime at </> "oidc")
  kept <- cached cache
  time <- seconds
  case kept of
    -- After a failure, the next attempt waits a minute.
    Just (Cached read' failed keys) | time - read' < 300 || time - failed < 60 -> pure keys
    _ -> do
      -- The provider's own document, which names its keys.
      discovery <- fetch (T.dropWhileEnd (== '/') issuer <> "/.well-known/openid-configuration")
      jwks <- case discovery >>= either (const Nothing) Just . eitherDecode' of
        Just (Discovery named uri) | named == issuer -> fetch uri
        _ -> pure Nothing
      -- A key that cannot be read fails them all, so that the keys read before
      -- stay.
      case jwks >>= either (const Nothing) Just . eitherDecode' >>= \(Jwks found) -> catMaybes <$> traverse signingKey found of
        Just keys -> do
          store cache (Cached time 0 keys)
          pure keys
        Nothing -> do
          logLine ("the keys of " ++ T.unpack issuer ++ " could not be read")
          let (read', keys) = case kept of
                Just (Cached earlier _ kept) -> (earlier, kept)
                Nothing -> (0, [])
          store cache (Cached read' time keys)
          pure keys
