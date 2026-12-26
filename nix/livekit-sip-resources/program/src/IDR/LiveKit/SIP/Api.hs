module IDR.LiveKit.SIP.Api
  ( Api,
    connect,
    inventory,
    list,
    create,
    update,
    remove,
  )
where

import Control.Monad (forM, unless, when)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (trySync)
import IDR.LiveKit.SIP.Types
import IDR.LiveKit.Token (signToken)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (statusCode)
import System.Environment (getEnv)
import System.FilePath ((</>))

data Api = Api HTTP.Manager HTTP.Request Text Text

connect :: Text -> IO Api
connect url = do
  dir <- getEnv "CREDENTIALS_DIRECTORY"
  let load name = do
        raw <- BS.readFile (dir </> name)
        case TE.decodeUtf8' raw of
          Right t | let v = T.dropWhileEnd (\c -> c == '\n' || c == '\r') t, not (T.null v) -> pure v
          _ -> fail ("Missing or invalid " ++ name)
  request <- HTTP.parseRequest (T.unpack url)
  -- Retrying a disconnected POST can duplicate a successful create.
  manager <-
    HTTP.newManager
      (HTTP.managerSetProxy HTTP.noProxy tlsManagerSettings)
        { HTTP.managerResponseTimeout = HTTP.responseTimeoutMicro 5000000,
          HTTP.managerRetryableException = const False
        }
  Api manager request <$> load "api-key" <*> load "api-secret"

suffix :: Kind -> String
suffix Inbound = "SIPInboundTrunk"
suffix Outbound = "SIPOutboundTrunk"
suffix Dispatch = "SIPDispatchRule"

-- Timeouts, including HTTP 408, can follow a successful write. HTTP
-- exceptions can include the credentials.
rpc :: Api -> String -> Value -> IO (Either Int Object)
rpc (Api manager request issuer secret) operation payload = do
  token <- signToken issuer secret ["sip" .= object ["admin" .= True]]
  let req =
        request
          { HTTP.method = "POST",
            HTTP.path = "/twirp/livekit.SIP/" <> BC.pack operation,
            HTTP.requestHeaders = [("Authorization", "Bearer " <> token), ("Content-Type", "application/json")],
            HTTP.requestBody = HTTP.RequestBodyLBS (encode payload),
            HTTP.redirectCount = 0
          }
  response <- trySync (HTTP.httpLbs req manager)
  case response of
    Left _ -> fail (operation ++ " failed to reach LiveKit")
    Right resp -> case statusCode (HTTP.responseStatus resp) of
      200 | Just body <- decode (HTTP.responseBody resp) -> pure (Right body)
      code | code `elem` [400, 401, 403, 404, 409, 412, 422] -> pure (Left code)
      code -> fail (operation ++ " failed: HTTP " ++ show code)

accepted :: Either Int Object -> IO Object
accepted = either (fail . ("LiveKit rejected request: HTTP " ++) . show) pure

-- LiveKit's ListSIP* handlers consume the complete store iterator when
-- called without filters. Missing items or duplicate IDs invalidate the read.
list :: Api -> Kind -> IO (Groups Object)
list api kind = do
  response <- accepted =<< rpc api ("List" ++ suffix kind) (object [])
  items <- field response "items" :: IO [Object]
  indexed <- forM items $ \obj -> do
    ident <- field obj (idField kind)
    when (T.null ident) (fail "Missing LiveKit SIP ID")
    pure (Resource kind ident, content kind obj)
  let found = Map.fromList indexed
  unless (length indexed == Map.size found) (fail "Duplicate LiveKit SIP ID")
  pure found

inventory :: Api -> IO (Groups Object)
inventory api = Map.unions <$> traverse (list api) [Inbound, Outbound, Dispatch]

create :: Api -> Kind -> Object -> IO (Either Int Text)
create api k body = do
  let key = if k == Dispatch then "dispatch_rule" else "trunk"
  result <- rpc api ("Create" ++ suffix k) (object [key .= body])
  forM result $ \response -> do
    ident <- field response (idField k)
    when (T.null ident) (fail "LiveKit omitted the created ID")
    pure ident

update :: Api -> Kind -> Text -> Object -> IO ()
update api k ident body = do
  response <- accepted =<< rpc api ("Update" ++ suffix k) (object [idField k .= ident, "replace" .= body])
  returned <- field response (idField k)
  unless (returned == ident) (fail "Unexpected ID in LiveKit update response")

remove :: Api -> Kind -> Text -> IO ()
remove api k ident = do
  let operation = if k == Dispatch then "DeleteSIPDispatchRule" else "DeleteSIPTrunk"
  response <- accepted =<< rpc api operation (object [idField k .= ident])
  returned <- field response (idField k)
  unless (returned == ident) (fail "Unexpected ID in LiveKit removal response")
