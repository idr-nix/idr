module Api (Api, connect, guardWrites, counts, get, pages, post, json) where

import Control.Exception (catch)
import Control.Monad (unless, void, when)
import Data.Aeson (FromJSON, Value, eitherDecode, encode, (.:))
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (parseEither)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (Method, hAccept, hAuthorization, hContentType, statusCode)

data Api = Api
  { manager :: Http.Manager,
    base :: Http.Request,
    beforeWrite :: IO (),
    requests :: IORef Int,
    writes :: IORef Int
  }

connect :: Int -> Text -> Bool -> FilePath -> IO Api
connect port context token file = do
  credential <- BS.dropWhileEnd (`elem` ['\n', '\r']) <$> BS.readFile file
  when (BS.null credential || BS.any (`elem` ['\n', '\r']) credential) $ fail "Invalid SonarQube credential"
  req <- Http.parseRequest ("http://[::1]:" <> show port <> Text.unpack context)
  let auth
        | token = req {Http.requestHeaders = [(hAuthorization, "Bearer " <> credential)]}
        | otherwise = Http.applyBasicAuth "admin" credential req
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings)
  Api manager auth (fail "No write authority") <$> newIORef 0 <*> newIORef 0

guardWrites :: Api -> IO () -> Api
guardWrites api check = api {beforeWrite = check}

counts :: Api -> IO (Int, Int)
counts api = (,) <$> readIORef api.requests <*> readIORef api.writes

type Parameters = [(Text, Text)]

pairs :: Parameters -> [(BS.ByteString, BS.ByteString)]
pairs = map (\(key, value) -> (encodeUtf8 key, encodeUtf8 value))

request :: Api -> Text -> Http.Request -> IO BL.ByteString
request api path request0 = do
  let method = Http.method request0
      label = "SonarQube " <> BS.unpack method <> " " <> Text.unpack path
      req =
        request0
          { Http.path = BS.dropWhileEnd (== '/') (Http.path api.base) <> encodeUtf8 path,
            Http.requestHeaders = (hAccept, "application/json") : Http.requestHeaders request0,
            Http.redirectCount = 0
          }
  when (method /= "GET") $ api.beforeWrite >> modifyIORef' api.writes (+ 1)
  modifyIORef' api.requests (+ 1)
  -- HTTP exceptions can contain the authorization header.
  response <- catch (Http.httpLbs req api.manager) $ \(_ :: Http.HttpException) -> fail (label <> " failed")
  let code = statusCode (Http.responseStatus response)
  unless (code >= 200 && code < 300) $ fail (label <> " returned HTTP " <> show code)
  pure (Http.responseBody response)

get :: (FromJSON a) => Api -> Text -> Parameters -> IO a
get api path params = do
  body <- request api path (Http.setQueryString [(k, Just v) | (k, v) <- pairs params] api.base)
  either (const $ fail ("Invalid response at " <> Text.unpack path)) pure (eitherDecode body)

pages :: (FromJSON a) => Api -> Text -> Parameters -> Text -> IO [a]
pages api path params field = go 1 0 Nothing
  where
    (index, size, paging)
      | path == "/api/qualitygates/search" = ("page", "pageSize", "paging")
      | Text.isPrefixOf "/api/v2/" path = ("pageIndex", "pageSize", "page")
      | otherwise = ("p", "ps", "paging")
    parse o = do
      p <- o .: paging
      (,,,) <$> p .: "pageIndex" <*> p .: "pageSize" <*> p .: "total" <*> o .: Key.fromText field
    go n seen previous = do
      o <- get api path ((index, Text.pack (show (n :: Int))) : (size, "100") : params)
      (actual, limit, total, rows) <- either fail pure (parseEither parse o)
      let count = seen + length rows
      unless (actual == n && count <= total && maybe True (== total) previous && (count == total || (limit > 0 && length rows == limit))) $
        fail ("Incomplete inventory at " <> Text.unpack path)
      if count == total then pure rows else (rows <>) <$> go (n + 1) count (Just total)

post :: Api -> Text -> Parameters -> IO ()
post api path params = void $ request api path (Http.urlEncodedBody (pairs params) api.base)

json :: Api -> Method -> Text -> Value -> IO ()
json api method path body =
  let mime = if method == "PATCH" then "application/merge-patch+json" else "application/json"
   in void $
        request
          api
          path
          api.base
            { Http.method = method,
              Http.requestBody = Http.RequestBodyLBS (encode body),
              Http.requestHeaders = (hContentType, mime) : Http.requestHeaders api.base
            }
