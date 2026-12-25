-- Requests to the members' own HTTP interface, over the mesh: the health
-- that needs no credentials, and the S3 and admin APIs as the root user.
module IDR.RustFS.Http
  ( Manager,
    newManager,
    Health (..),
    whole,
    alive,
    health,
    Credentials (..),
    Answer (..),
    Api (..),
    request,
    requestWith,
    requestJson,
    refusal,
  )
where

import Control.Exception (fromException)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteArray (convert)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.CaseInsensitive qualified as CI
import Data.IORef (IORef, modifyIORef')
import Data.List (sortOn)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, formatTime, getCurrentTime)
import IDR.Common.Log (describe, trySync)
import Network.HTTP.Client (Manager, defaultManagerSettings, httpLbs, managerResponseTimeout, parseRequest, responseBody, responseStatus, responseTimeoutMicro)
import Network.HTTP.Client qualified as Client
import Network.HTTP.Types (urlEncode)
import Network.HTTP.Types.Status (statusCode)

newManager :: IO Manager
newManager = Client.newManager defaultManagerSettings {managerResponseTimeout = responseTimeoutMicro 10000000}

-- A member's own view, if it answers: whether it serves, whether the sets
-- of drives can be read and written, and how many of the cluster's drives it
-- does not reach.
data Health = Health {answers :: Bool, ready :: Bool, readQuorum :: Bool, writeQuorum :: Bool, unavailable :: Int}
  deriving (Eq, Show)

-- Whether the member serves and reaches every drive.
whole :: Health -> Bool
whole h = h.ready && h.unavailable == 0

probe :: Manager -> Text -> String -> IO (Maybe (Int, BL.ByteString))
probe manager authority path = do
  answer <- trySync (parseRequest ("http://" <> T.unpack authority <> path) >>= (`httpLbs` manager))
  pure (either (const Nothing) (\response -> Just (statusCode (responseStatus response), responseBody response)) answer)

-- Whether the member's process answers at all.
alive :: Manager -> Text -> IO Bool
alive manager authority = (== Just 200) . fmap fst <$> probe manager authority "/health"

-- A member that does not answer serves nothing.
health :: Manager -> Text -> IO Health
health manager authority = do
  answer <- probe manager authority "/health/ready"
  let storage = withObject "health" $ \o -> do
        s <- o .: "details" >>= (.: "storage")
        (,,,) <$> s .:? "readQuorum" .!= False <*> s .:? "writeQuorum" .!= False <*> s .: "unavailableDrives" <*> s .: "missingDrives"
  -- An answer that does not list the drives tells nothing of them, so it
  -- counts as none: a restart then waits for a member that may lack drives.
  pure $ case answer of
    Just (status, body) | Just (readable, writable, gone, missing) <- decode body >>= parseMaybe storage -> Health True (status == 200) readable writable (length (gone :: [Value]) + length (missing :: [Value]))
    _ -> Health False False False False 0

-- The root user. `previous` is its secret key before the last change, or
-- the same one: the members take a new key by turns, so for a while some
-- of them accept only the earlier one.
data Credentials = Credentials {accessKey :: Text, secretKey :: ByteString, previous :: ByteString, region :: Text}

-- What the requests of one pass share, with the count of those sent.
data Api = Api {manager :: Manager, credentials :: Credentials, sent :: IORef Int, mayWrite :: IO Bool}

data Answer = Answer {status :: Int, body :: BL.ByteString}

hex :: ByteString -> ByteString
hex = convertToBase Base16

sha256 :: ByteString -> ByteString
sha256 bytes = hex (convert (hash bytes :: Digest SHA256))

mac :: ByteString -> ByteString -> ByteString
mac key message = convert (hmacGetDigest (hmac key message :: HMAC SHA256))

-- AWS Signature Version 4 for the service `s3`, with the body's hash.
-- `further` are headers of the request that are signed too.
authorize :: Credentials -> ByteString -> UTCTime -> ByteString -> ByteString -> ByteString -> [(ByteString, ByteString)] -> [(ByteString, ByteString)] -> ByteString -> [(ByteString, ByteString)]
authorize c secret now method authority path query further payload =
  [ ("x-amz-date", stamp),
    ("x-amz-content-sha256", digest),
    ("authorization", "AWS4-HMAC-SHA256 Credential=" <> TE.encodeUtf8 c.accessKey <> "/" <> scope <> ", SignedHeaders=" <> names <> ", Signature=" <> hex (mac signing toSign))
  ]
  where
    time format = BC.pack (formatTime defaultTimeLocale format now)
    day = time "%Y%m%d"
    stamp = time "%Y%m%dT%H%M%SZ"
    digest = sha256 payload
    region' = TE.encodeUtf8 c.region
    scope = BS.intercalate "/" [day, region', "s3", "aws4_request"]
    headers = sortOn fst ([("host", authority), ("x-amz-content-sha256", digest), ("x-amz-date", stamp)] ++ further)
    names = BS.intercalate ";" (map fst headers)
    canonical =
      BS.intercalate "\n" $
        [method, encodePath path, encodeQuery query]
          ++ [name <> ":" <> v | (name, v) <- headers]
          ++ ["", names, digest]
    toSign = BS.intercalate "\n" ["AWS4-HMAC-SHA256", stamp, scope, sha256 canonical]
    signing = foldl mac ("AWS4" <> secret) [day, region', "s3", "aws4_request"]

encodePath :: ByteString -> ByteString
encodePath = BS.intercalate "/" . map (urlEncode True) . BC.split '/'

encodeQuery :: [(ByteString, ByteString)] -> ByteString
encodeQuery query = BS.intercalate "&" [urlEncode True k <> "=" <> urlEncode True v | (k, v) <- sortOn fst query]

-- A signed request to `<host>:<port>`, with seconds to wait for its answer
-- and further headers, in lower case. An answer that does not come is an
-- error, as is a request that cannot be sent. A member that refuses the
-- root user's key is asked again with the earlier one.
requestWith :: Api -> Int -> ByteString -> Text -> ByteString -> [(ByteString, ByteString)] -> ByteString -> [(ByteString, ByteString)] -> IO (Either String Answer)
requestWith api seconds method authority path query payload further = do
  first <- send api.credentials.secretKey
  case first of
    Right a | a.status == 403 && api.credentials.previous /= api.credentials.secretKey -> either (const first) (\b -> if b.status == 403 then first else Right b) <$> send api.credentials.previous
    _ -> pure first
  where
    -- A retry with the previous key is another write, and the lease or
    -- the declaration can change while the first request is in flight.
    send secret = do
      allowed <- if method == "GET" then pure True else api.mayWrite
      if allowed then perform secret else pure (Left "this member no longer holds the lease or declaration")
    perform secret = do
      modifyIORef' api.sent (+ 1)
      now <- getCurrentTime
      answer <- trySync $ do
        initial <- parseRequest ("http://" <> T.unpack authority)
        let asked =
              initial
                { Client.method = method,
                  Client.path = encodePath path,
                  Client.queryString = encodeQuery query,
                  Client.requestBody = Client.RequestBodyBS payload,
                  Client.requestHeaders = map (\(name, v) -> (CI.mk name, v)) (further ++ authorize api.credentials secret now method (TE.encodeUtf8 authority) path query further payload),
                  Client.responseTimeout = responseTimeoutMicro (seconds * 1000000)
                }
        httpLbs asked api.manager
      pure (either (Left . failure) (\response -> Right (Answer (statusCode (responseStatus response)) (responseBody response))) answer)
    -- http-client shows a failed request whole, with the headers that hold
    -- the time and the body's hash.
    failure err = case fromException err of
      Just (Client.HttpExceptionRequest _ content) -> show content
      _ -> describe err

-- What a refusal says, without the request's ID, which differs each time.
refusal :: Answer -> String
refusal a = "status " <> show a.status <> ": " <> BC.unpack (fst (BS.breakSubstring "<RequestId>" (BS.take 300 (BL.toStrict a.body))))

request :: Api -> Int -> ByteString -> Text -> ByteString -> [(ByteString, ByteString)] -> ByteString -> IO (Either String Answer)
request api seconds method authority path query payload = requestWith api seconds method authority path query payload []

-- The answer's JSON when the status is 200; otherwise what went wrong.
requestJson :: (FromJSON a) => Api -> Int -> ByteString -> Text -> ByteString -> [(ByteString, ByteString)] -> Maybe Value -> IO (Either String a)
requestJson api seconds method authority path query payload = do
  answer <- request api seconds method authority path query (maybe BS.empty (BL.toStrict . encode) payload)
  pure $ case answer of
    Left err -> Left err
    Right a
      | a.status == 200 -> either (Left . (("an answer that is not understood: ") <>)) Right (eitherDecode a.body)
      | otherwise -> Left (refusal a)
