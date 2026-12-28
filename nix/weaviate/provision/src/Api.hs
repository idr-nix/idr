module Api (Api, connect, guardWrites, counts, segment, get, found, post, put, delete) where

import Control.Exception (catch)
import Control.Monad (unless, void)
import Data.Aeson (FromJSON, Value, eitherDecode, encode)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (Method, hAuthorization, hContentType, statusCode, urlEncode)

data Api = Api
  { manager :: Http.Manager,
    base :: String,
    key :: ByteString,
    beforeWrite :: IO (),
    requests :: IORef Int,
    writes :: IORef Int
  }

connect :: Int -> FilePath -> IO Api
connect port file = do
  key <- BS.dropWhileEnd (== '\n') <$> BS.readFile file
  unless (not (BS.null key) && BS.all (> ' ') key) (fail "Invalid Weaviate API key")
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings)
  Api manager ("http://[::1]:" <> show port <> "/v1") key (fail "No write authority") <$> newIORef 0 <*> newIORef 0

guardWrites :: Api -> IO () -> Api
guardWrites api check = api {beforeWrite = check}

counts :: Api -> IO (Int, Int)
counts api = (,) <$> readIORef api.requests <*> readIORef api.writes

segment :: Text -> Text
segment = T.decodeUtf8 . urlEncode True . T.encodeUtf8

request :: Api -> Method -> Text -> Maybe Value -> IO (Int, BL.ByteString)
request api method path body = do
  initial <- Http.parseRequest (api.base <> T.unpack path)
  let req =
        initial
          { Http.method = method,
            Http.requestHeaders = [(hAuthorization, "Bearer " <> api.key), (hContentType, "application/json")],
            Http.requestBody = maybe mempty (Http.RequestBodyLBS . encode) body,
            Http.redirectCount = 0
          }
  unless (method == "GET") $ do
    api.beforeWrite
    modifyIORef' api.writes (+ 1)
  modifyIORef' api.requests (+ 1)
  -- HTTP exceptions can contain the request headers.
  response <- catch (Http.httpLbs req api.manager) $ \(_ :: Http.HttpException) ->
    fail ("Weaviate did not answer " <> BS.unpack method <> " " <> T.unpack path)
  let status = statusCode (Http.responseStatus response)
  unless ((status >= 200 && status < 300) || (method == "GET" && status == 404)) $
    fail ("Weaviate " <> BS.unpack method <> " " <> T.unpack path <> " returned HTTP " <> show status)
  pure (status, Http.responseBody response)

found :: (FromJSON a) => Api -> Text -> IO (Maybe a)
found api path = do
  (status, body) <- request api "GET" path Nothing
  if status == 404
    then pure Nothing
    else Just <$> either fail pure (eitherDecode body)

get :: (FromJSON a) => Api -> Text -> IO a
get api path = found api path >>= maybe (fail ("Missing Weaviate resource " <> T.unpack path)) pure

post, put :: Api -> Text -> Value -> IO ()
post api path = void . request api "POST" path . Just
put api path = void . request api "PUT" path . Just

delete :: Api -> Text -> IO ()
delete api path = void (request api "DELETE" path Nothing)
