-- | Grafana's HTTP API on the loopback address, as the provisioner's user,
-- who signs in with a token that Grafana's own key set verifies.
module IDR.Grafana.Provision.Api
  ( Api,
    beforeWrite,
    ApiError (..),
    keygen,
    connect,
    call,
    expect,
    found,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (unless)
import Crypto.Error (CryptoFailable (..))
import Crypto.PubKey.Ed25519 qualified as Ed25519
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as Aeson
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64.URL qualified as Base64
import Data.ByteString.Lazy qualified as LBS
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (..), privateFile, write)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (HeaderName, Method, Status (..), hContentType, hHost)
import System.FilePath ((</>))

data Api = Api
  { manager :: Http.Manager,
    base :: String,
    -- The host that Grafana answers, unless it answers any.
    host :: Maybe ByteString,
    secret :: Ed25519.SecretKey,
    beforeWrite :: IO ()
  }

data ApiError = ApiError Method Text Int LBS.ByteString

instance Show ApiError where
  show (ApiError method path status body) =
    show method <> " " <> Text.unpack path <> " answered " <> show status <> ": " <> take 2000 (Text.unpack (Text.decodeUtf8Lenient (LBS.toStrict body)))

instance Exception ApiError

-- | The provisioner's key, and the key set that Grafana verifies its
-- tokens with, which Grafana reads when it starts.
keygen :: FilePath -> IO ()
keygen directory = do
  key <- Ed25519.generateSecretKey
  let public = Ed25519.toPublic key
      jwks =
        object
          [ "keys"
              .= [ object
                     [ "kty" .= ("OKP" :: Text),
                       "crv" .= ("Ed25519" :: Text),
                       "use" .= ("sig" :: Text),
                       "alg" .= ("EdDSA" :: Text),
                       "x" .= Text.decodeUtf8 (Base64.encodeUnpadded (convert public))
                     ]
                 ]
          ]
  secretFile <- privateFile (directory </> "key")
  write Atomic (Just 0o600) secretFile (convert key)
  publicFile <- privateFile (directory </> "jwks.json")
  write Atomic (Just 0o600) publicFile (LBS.toStrict (Aeson.encode jwks))

connect :: String -> Maybe String -> FilePath -> IO Api
connect url host' keyPath = do
  bytes <- BS.readFile keyPath
  key <- case Ed25519.secretKey bytes of
    CryptoPassed key -> pure key
    CryptoFailed problem -> fail ("The provisioner's key " <> keyPath <> " is no Ed25519 key: " <> show problem)
  manager' <- Http.newManager Http.defaultManagerSettings {Http.managerResponseTimeout = Http.responseTimeoutMicro 60000000}
  pure Api {manager = manager', base = url, host = Text.encodeUtf8 . Text.pack <$> host', secret = key, beforeWrite = pure ()}

token :: Api -> IO ByteString
token api = do
  now <- floor <$> getPOSIXTime :: IO Integer
  let encode = Base64.encodeUnpadded . LBS.toStrict . Aeson.encode
      header = encode (object ["alg" .= ("EdDSA" :: Text), "typ" .= ("JWT" :: Text)])
      claims =
        encode
          ( object
              [ "iss" .= ("idr-grafana-provision" :: Text),
                "sub" .= ("idr-provisioner" :: Text),
                "role" .= ("GrafanaAdmin" :: Text),
                "iat" .= now,
                "exp" .= (now + 300)
              ]
          )
      signed = header <> "." <> claims
      signature = Ed25519.sign (secret api) (Ed25519.toPublic (secret api)) signed
  pure (signed <> "." <> Base64.encodeUnpadded (convert signature))

tokenHeader :: HeaderName
tokenHeader = "X-Idr-Provisioner"

-- | A request, with its status and body.
call :: Api -> Method -> Text -> Maybe Value -> IO (Int, LBS.ByteString)
call api method path body = do
  initial <- Http.parseRequest (base api <> Text.unpack path)
  bearer <- token api
  let request =
        initial
          { Http.method = method,
            Http.requestHeaders =
              [(tokenHeader, bearer), ("Accept", "application/json")]
                ++ maybe [] (\name -> [(hHost, name)]) (host api)
                ++ maybe [] (const [(hContentType, "application/json")]) body,
            -- The log shows the request of a connection that fails.
            Http.redactHeaders = Set.insert tokenHeader (Http.redactHeaders initial),
            Http.requestBody = maybe mempty (Http.RequestBodyLBS . Aeson.encode) body
          }
  unless (method == "GET") (beforeWrite api)
  response <- Http.httpLbs request (manager api)
  pure (statusCode (Http.responseStatus response), Http.responseBody response)

-- | A request that must succeed, with its body as JSON.
expect :: Api -> Method -> Text -> Maybe Value -> IO Value
expect api method path body = do
  (status, answer) <- call api method path body
  if status >= 200 && status < 300
    then pure (either (const Aeson.Null) id (Aeson.eitherDecode answer))
    else throwIO (ApiError method path status answer)

-- | A read whose 404 means that the resource does not exist.
found :: Api -> Text -> IO (Maybe Value)
found api path = do
  (status, answer) <- call api "GET" path Nothing
  case status of
    404 -> pure Nothing
    _
      | status >= 200 && status < 300 -> pure (Aeson.decode answer)
      | otherwise -> throwIO (ApiError "GET" path status answer)
