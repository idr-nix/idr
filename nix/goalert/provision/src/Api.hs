module Api (Api, connect, counts, inventory, mutate) where

import Control.Exception (catch)
import Control.Monad (unless, when)
import Data.Aeson (Object, Value, eitherDecode, encode, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseEither)
import Data.ByteString.Char8 qualified as BS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (hAuthorization, hContentType, statusCode)

data Api = Api
  { manager :: Http.Manager,
    request :: Http.Request,
    credential :: FilePath,
    requests :: IORef Int,
    writes :: IORef Int
  }

connect :: Int -> String -> FilePath -> IO Api
connect port prefix key = do
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings)
  request <- Http.parseRequest ("http://127.0.0.1:" <> show port <> prefix <> "/api/graphql")
  Api manager request key <$> newIORef 0 <*> newIORef 0

counts :: Api -> IO (Int, Int)
counts api = (,) <$> readIORef api.requests <*> readIORef api.writes

inventory :: Api -> Value -> IO Object
inventory api = call api "Inventory"

mutate :: Api -> IO () -> Text -> Value -> IO Object
mutate api guardWrite operation input = do
  guardWrite
  modifyIORef' api.writes (+ 1)
  call api operation (object ["input" .= input])

-- GoAlert stores the operation document with the API key. Sending only
-- variables and the operation name also works with a replacement key.
call :: Api -> Text -> Value -> IO Object
call api operation variables = do
  token <- BS.dropWhileEnd (`elem` ['\r', '\n']) <$> BS.readFile api.credential
  when (BS.null token || BS.any (`elem` ['\r', '\n']) token) (fail "Invalid GoAlert API key")
  let request =
        api.request
          { Http.method = "POST",
            Http.requestBody = Http.RequestBodyLBS (encode (object ["operationName" .= operation, "variables" .= variables])),
            Http.requestHeaders = [(hAuthorization, "Bearer " <> token), (hContentType, "application/json")],
            Http.redirectCount = 0
          }
      label = "GoAlert " <> T.unpack operation
  modifyIORef' api.requests (+ 1)
  -- Both the request and GraphQL errors can contain secret action arguments.
  response <- catch (Http.httpLbs request api.manager) $ \(_ :: Http.HttpException) -> fail (label <> " failed")
  let code = statusCode (Http.responseStatus response)
  unless (code == 200) (fail (label <> " returned HTTP " <> show code))
  let parse = withObject "response" $ \o -> do
        errors <- o .:? "errors"
        unless (maybe True null (errors :: Maybe [Value])) (fail "GraphQL errors")
        o .: "data"
  either (const $ fail (label <> " rejected or incomplete")) pure (eitherDecode (Http.responseBody response) >>= parseEither parse)
