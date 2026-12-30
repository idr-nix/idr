module Api (Plan (..), Api, Job (..), Registration (..), connect, jobs, register, unused, retire) where

import Control.Exception (catch)
import Control.Monad (unless, when)
import Data.Aeson (FromJSON (..), Value, eitherDecode, encode, object, withObject, (.:), (.=))
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as L
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import GHC.Generics (Generic)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (Method, statusCode)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.IO.Error (catchIOError, ioeGetErrorString)
import Webhook qualified

data Plan = Plan
  { unit :: String,
    socket :: FilePath,
    url :: String,
    endpoint :: String,
    registry :: FilePath,
    capacity :: Int,
    pollInterval :: Int,
    webhook :: Maybe Webhook.Config,
    labels :: [Text]
  }
  deriving (Generic, FromJSON)

data Api = Api Http.Manager Http.Request B.ByteString

data Job = Job {jobId :: Integer, handle :: Text, waiting :: Bool}

instance FromJSON Job where
  parseJSON = withObject "job" $ \o -> do
    ident <- o .: "id"
    attempt <- o .: "handle"
    status <- o .: "status"
    unless (status `elem` ["waiting", "running" :: Text]) $ fail "unexpected job state"
    pure (Job ident attempt (status == "waiting"))

data Registration = Registration {number :: Integer, uuid :: Text}

data Runner = Runner Text Bool Text

instance FromJSON Runner where
  parseJSON = withObject "runner" $ \o -> Runner <$> o .: "uuid" <*> o .: "ephemeral" <*> o .: "version"

data Created = Created Registration Text

instance FromJSON Created where
  parseJSON = withObject "registration" $ \o -> do
    reg <- Registration <$> o .: "id" <*> o .: "uuid"
    token <- o .: "token"
    when (reg.number <= 0 || T.null reg.uuid || T.null token) $ fail "invalid registration"
    pure (Created reg token)

connect :: Plan -> IO Api
connect plan = do
  dir <- getEnv "CREDENTIALS_DIRECTORY"
  token <- B.dropWhileEnd (`elem` ['\r', '\n']) <$> B.readFile (dir </> "token")
  when (B.null token || B.any (`elem` ['\r', '\n']) token) $ fail "Invalid Forgejo API token"
  req <- Http.parseRequest plan.endpoint
  manager <- Http.newManager tlsManagerSettings {Http.managerResponseTimeout = Http.responseTimeoutMicro 10000000}
  let base = req {Http.requestHeaders = [("Authorization", "token " <> token), ("Content-Type", "application/json")], Http.redirectCount = 0}
  pure $ Api manager base (encodeUtf8 (T.intercalate "," plan.labels))

request :: Api -> Method -> B.ByteString -> Maybe Value -> IO (Maybe L.ByteString)
request (Api manager base labelList) method suffix body = do
  let req =
        Http.setQueryString
          query
          base
            { Http.method = method,
              Http.path = Http.path base <> suffix,
              Http.requestBody = Http.RequestBodyLBS (maybe L.empty encode body)
            }
      query = [("labels", Just labelList) | suffix == "/jobs"]
      operation = "Forgejo " ++ B.unpack method ++ " runners" ++ B.unpack suffix
  response <- Http.httpLbs req manager `catch` \(_ :: Http.HttpException) -> fail (operation ++ " failed")
  case statusCode (Http.responseStatus response) of
    404 | suffix /= "/jobs" && method /= "POST" -> pure Nothing
    code | code >= 200 && code < 300 -> pure (Just (Http.responseBody response))
    code -> fail (operation ++ " returned HTTP " ++ show code)

decoded :: (FromJSON a) => L.ByteString -> IO a
decoded = either (const $ fail "Invalid Forgejo response") pure . eitherDecode

jobs :: Api -> IO [Job]
jobs api = do
  Just body <- request api "GET" "/jobs" Nothing
  -- Forgejo returns null when no jobs match.
  fromMaybe [] <$> decoded body

register :: Api -> Plan -> Job -> IO (Registration, Text)
register api plan job = do
  let name = plan.unit ++ "-" ++ show job.jobId
      create = do
        Just body <- request api "POST" "" (Just (object ["name" .= name, "ephemeral" .= True]))
        Created reg token <- decoded body
        pure (reg, token)
  -- A lost reply can leave an unused runner. Names are not unique, so
  -- without the returned UUID it is unsafe to retire one automatically.
  create `catchIOError` \err ->
    fail (ioeGetErrorString err ++ ". Check Forgejo for an unused ephemeral runner named " ++ name)

path :: Registration -> B.ByteString
path reg = "/" <> B.pack (show reg.number)

-- An ID can refer to a different runner after a database restore.
lookupRunner :: Api -> Registration -> IO (Maybe Runner)
lookupRunner api reg = do
  response <- request api "GET" (path reg) Nothing
  traverse decoded response >>= \case
    Just r@(Runner u True _) | u == reg.uuid -> pure (Just r)
    _ -> pure Nothing

unused :: Api -> Registration -> IO Bool
unused api reg =
  lookupRunner api reg >>= \case
    Just (Runner _ _ version) -> pure (T.null version)
    Nothing -> pure False

retire :: Api -> Registration -> IO ()
retire api reg = do
  owned <- lookupRunner api reg
  mapM_ (\_ -> request api "DELETE" (path reg) Nothing) owned
