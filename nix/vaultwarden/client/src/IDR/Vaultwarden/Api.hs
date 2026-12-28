{-# LANGUAGE DeriveAnyClass #-}

-- Vaultwarden's HTTP API with an account's or an organization's API key.
module IDR.Vaultwarden.Api
  ( Settings (..),
    Api,
    Scope (..),
    Failure (..),
    Counts (..),
    connect,
    readCounts,
    countSession,
    countWrite,
    credentialFile,
    credential,
    authorize,
    fetch,
    send,
    parsed,
    refusable,
  )
where

import Control.Exception (Exception (..), catch, throwIO)
import Control.Monad (void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File (readRegularFile)
import IDR.Common.Log (trySync)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (Method, Query, hAuthorization, statusCode)
import System.Environment (getEnv)
import System.FilePath ((</>))

data Settings = Settings
  { url :: String,
    account :: Text,
    device :: Text
  }
  deriving (Generic, FromJSON)

-- An organization's key opens only its directory import. Its credential is
-- named in the second field.
data Scope = Account | Directory Text FilePath
  deriving (Eq, Ord)

-- Refused: the server examined the request and declined it. Unavailable: the
-- answer says nothing about the vault. That includes 401, which Vaultwarden
-- also gives while its database is down. Stopped: the vault or the
-- declaration needs a person.
data Failure = Refused String | Unavailable String | Stopped String
  deriving (Show)

instance Exception Failure where
  displayException = \case
    Refused message -> message
    Unavailable message -> message
    Stopped message -> message

refusable :: IO a -> IO (Either String a)
refusable action =
  (Right <$> action) `catch` \case
    Refused message -> pure (Left message)
    failure -> throwIO failure

data Counts = Counts {requests :: Int, writes :: Int, sessions :: Int}

data Api = Api
  { settings :: Settings,
    manager :: Http.Manager,
    base :: Http.Request,
    tokens :: IORef (Map Scope (ByteString, Double)),
    counts :: IORef Counts
  }

connect :: Settings -> IO Api
connect settings = do
  -- A repeated POST could follow a success whose reply was lost.
  manager <-
    Http.newManager
      (Http.managerSetProxy Http.noProxy tlsManagerSettings)
        { Http.managerResponseTimeout = Http.responseTimeoutMicro 30000000,
          Http.managerRetryableException = const False
        }
  base <- Http.parseRequest settings.url
  Api settings manager base <$> newIORef Map.empty <*> newIORef (Counts 0 0 0)

readCounts :: Api -> IO Counts
readCounts api = readIORef api.counts

countSession, countWrite :: Api -> IO ()
countSession api = modifyIORef' api.counts (\c -> c {sessions = c.sessions + 1})
countWrite api = modifyIORef' api.counts (\c -> c {writes = c.writes + 1})

credentialFile :: FilePath -> IO FilePath
credentialFile name = (</> name) <$> getEnv "CREDENTIALS_DIRECTORY"

credential :: FilePath -> IO Text
credential name = do
  raw <- readRegularFile =<< credentialFile name
  case T.dropWhileEnd (`elem` ['\r', '\n']) <$> T.decodeUtf8' raw of
    Right value | not (T.null value) -> pure value
    _ -> throwIO (Stopped ("Empty or invalid credential " ++ name))

-- Exceptions and answers can quote the request, so neither is reported.
exchange :: Api -> String -> Http.Request -> IO (Int, BL.ByteString)
exchange api label outgoing = do
  modifyIORef' api.counts (\c -> c {requests = c.requests + 1})
  trySync (Http.httpLbs outgoing {Http.redirectCount = 0} api.manager) >>= \case
    Left _ -> throwIO (Unavailable (label ++ " did not reach Vaultwarden"))
    Right response -> pure (statusCode (Http.responseStatus response), Http.responseBody response)

below :: Api -> ByteString -> ByteString
below api path = BS.dropWhileEnd (== '/') (Http.path api.base) <> path

access :: Api -> Scope -> IO ByteString
access api scope = do
  now <- getMonotonicTime
  Map.lookup scope <$> readIORef api.tokens >>= \case
    Just (token, end) | now < end -> pure token
    _ -> do
      let (client, file, granted) = case scope of
            Account -> ("user." <> api.settings.account, "client-secret", "api")
            Directory organization name -> ("organization." <> organization, name, "api.organization")
      secret <- credential file
      let form =
            [ ("grant_type", "client_credentials"),
              ("client_id", T.encodeUtf8 client),
              ("client_secret", T.encodeUtf8 secret),
              ("scope", granted),
              ("device_identifier", T.encodeUtf8 api.settings.device),
              ("device_name", "IDR"),
              ("device_type", "25")
            ]
      (status, body) <- exchange api "Sign-in" (Http.urlEncodedBody form api.base {Http.path = below api "/identity/connect/token"})
      when (status == 400) . throwIO $ case scope of
        Account -> Stopped "Vaultwarden refuses the account's API key"
        Directory _ _ -> Refused "Vaultwarden refuses the organization's API key"
      when (status /= 200) (throwIO (Unavailable ("Sign-in returned HTTP " ++ show status)))
      (token, seconds) <- parsed "Sign-in" (withObject "token" (\o -> (,) <$> o .: "access_token" <*> o .: "expires_in")) =<< decoded "Sign-in" body
      let bearer = T.encodeUtf8 token
      modifyIORef' api.tokens (Map.insert scope (bearer, now + seconds - 60))
      pure bearer

-- Shows a key that no longer works before a change depends on it.
authorize :: Api -> Scope -> IO ()
authorize api = void . access api

request :: Api -> Scope -> String -> Method -> ByteString -> Query -> Maybe Value -> IO BL.ByteString
request api scope label method path query body = attempt (2 :: Int)
  where
    attempt left = do
      token <- access api scope
      (status, answer) <-
        exchange api label . Http.setQueryString query $
          api.base
            { Http.method = method,
              Http.path = below api path,
              Http.requestHeaders = (hAuthorization, "Bearer " <> token) : [("Content-Type", "application/json") | Just _ <- [body]],
              Http.requestBody = Http.RequestBodyLBS (maybe "" encode body)
            }
      case status of
        _ | status >= 200 && status < 300 -> pure answer
        -- The server checks the token before it acts, so a repetition is safe.
        401 | left > 1 -> modifyIORef' api.tokens (Map.delete scope) >> attempt (left - 1)
        _
          | status >= 400 && status < 500 && status `notElem` [401, 408, 429] -> throwIO (Refused (label ++ " was refused with HTTP " ++ show status))
          | otherwise -> throwIO (Unavailable (label ++ " returned HTTP " ++ show status))

decoded :: String -> BL.ByteString -> IO Value
decoded label = maybe (throwIO (Unavailable (label ++ " gave an incomplete answer"))) pure . decode

parsed :: String -> (Value -> Parser a) -> Value -> IO a
parsed label parser = either (const (throwIO (Unavailable (label ++ " gave an unexpected answer")))) pure . parseEither parser

fetch :: Api -> String -> ByteString -> Query -> (Value -> Parser a) -> IO a
fetch api label path query parser =
  request api Account label "GET" path query Nothing >>= decoded label >>= parsed label parser

send :: Api -> Scope -> String -> Method -> ByteString -> Maybe Value -> IO ()
send api scope label method path body = do
  countWrite api
  _ <- request api scope label method path [] body
  pure ()
