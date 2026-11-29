-- Envoy's admin interface, at the address of the installed bootstrap.
module IDR.Envoy.Supervisor.Admin
  ( Method (..),
    admin,
    adminJSON,
    serving,
    Statistics,
    statistics,
    reasons,
    Reasons (..),
  )
where

import Control.Exception (bracketOnError)
import Data.Aeson (FromJSON (..), Value (..), eitherDecode', withObject, (.:), (.:?))
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe)
import Data.Scientific (Scientific, toBoundedInteger)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (trySync)
import IDR.Envoy.Supervisor.Runtime (Runtime (..), decodeFile)
import Network.HTTP.Client
import Network.HTTP.Types.Status (statusIsSuccessful)
import Network.Socket qualified as S
import Network.Socket.ByteString qualified as SB
import System.FilePath ((</>))
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Method = Get | Post

data Address = Pipe FilePath | Socket Text Int

newtype Bootstrap = Bootstrap Address

instance FromJSON Bootstrap where
  parseJSON = withObject "bootstrap" $ \o -> do
    address <- o .: "admin" >>= (.: "address")
    pipe <- address .:? "pipe"
    Bootstrap <$> case pipe of
      Just named -> Pipe <$> named .: "path"
      Nothing -> do
        socket <- address .: "socket_address"
        -- Envoy takes a port as a number or as its text.
        port <-
          socket .: "port_value" >>= \written -> case written of
            Number number | Just found <- toBoundedInteger number -> pure found
            String text | Just found <- readMaybe (T.unpack text) -> pure found
            _ -> fail "the admin interface has no port"
        (`Socket` port) <$> socket .: "address"

-- The answer to a request, within the given seconds; fails unless Envoy
-- answers with success.
admin :: Runtime -> Method -> Int -> String -> IO BL.ByteString
admin (Runtime run) verb seconds request = do
  Bootstrap address <- decodeFile (run </> "envoy.json")
  let (settings, base) = case address of
        Pipe socket -> (defaultManagerSettings {managerRawConnection = pure (\_ _ _ -> unix socket)}, "http://localhost")
        Socket host port ->
          let shown = if T.any (== ':') host then "[" ++ T.unpack host ++ "]" else T.unpack host
           in (defaultManagerSettings, "http://" ++ shown ++ ":" ++ show port)
  -- Straight to Envoy, whatever proxy the service's environment names.
  manager <- newManager (managerSetProxy noProxy settings) {managerResponseTimeout = responseTimeoutMicro (seconds * 1000000)}
  initial <- parseRequest base
  -- The query as written: Envoy takes its filter unescaped.
  let (resource, query) = break (== '?') request
      -- A connection for each request, closed after its answer.
      asked = initial {method = case verb of Get -> "GET"; Post -> "POST", path = BC.pack resource, queryString = BC.pack query, requestHeaders = [("Connection", "close")]}
  answer <- timeout (seconds * 1000000) (httpLbs asked manager)
  case answer of
    Just response | statusIsSuccessful (responseStatus response) -> pure (responseBody response)
    Just response -> fail ("Envoy's admin interface answered " ++ show (responseStatus response) ++ " to " ++ request)
    Nothing -> fail ("Envoy's admin interface did not answer " ++ request)
  where
    unix socket = bracketOnError (S.socket S.AF_UNIX S.Stream S.defaultProtocol) S.close $ \connection -> do
      S.connect connection (S.SockAddrUnix socket)
      makeConnection (SB.recv connection 8192) (SB.sendAll connection) (S.close connection)

adminJSON :: (Value -> Parser a) -> Runtime -> String -> IO a
adminJSON parser run request = do
  body <- admin run Get 2 request
  either fail pure (eitherDecode' body >>= parseEither parser)

-- The restart epoch of the Envoy that serves the admin interface, once it has
-- started; a new Envoy takes it over while it starts.
serving :: Runtime -> IO (Maybe Int)
serving run = either (const Nothing) id <$> trySync (adminJSON parser run "/server_info")
  where
    parser = withObject "server_info" $ \o -> do
      state <- o .: "state" :: Parser Text
      -- One that Envoy's drain flag file sets draining has started too.
      if state `elem` ["LIVE", "DRAINING"]
        then Just <$> (o .: "command_line_options" >>= (.: "restart_epoch"))
        else pure Nothing

-- A statistic's text, or its number.
type Statistics = Map Text (Either Text Scientific)

-- Envoy's statistics of its subscriptions to the installed files, the version
-- each last accepted and how many updates it refused, and of the listeners
-- and clusters that are not ready yet, by name.
statistics :: Runtime -> IO Statistics
statistics run = adminJSON parser run "/stats?format=json&filter=(version_text|update_rejected|listener_create_failure|warming_clusters|total_listeners_warming)$"
  where
    parser = withObject "stats" $ \o -> do
      stats <- o .: "stats"
      Map.fromList . catMaybes <$> mapM stat stats
    stat = withObject "stat" $ \o -> do
      name <- o .:? "name"
      value <- o .:? "value"
      pure $ case (name, value) of
        (Just named, Just (String text)) -> Just (named, Left text)
        (Just named, Just (Number number)) -> Just (named, Right number)
        _ -> Nothing

-- Why Envoy refused listeners and clusters, as it tells, by kind.
data Reasons = Reasons {listeners :: [Text], clusters :: [Text]}

reasons :: Runtime -> IO Reasons
reasons run = either (const (Reasons [] [])) id <$> trySync (adminJSON parser run "/config_dump")
  where
    parser = withObject "config_dump" $ \o -> do
      configs <- o .: "configs"
      Reasons <$> details "dynamic_listeners" configs <*> details "dynamic_active_clusters" configs
    details :: Text -> [Value] -> Parser [Text]
    details field configs = nub . catMaybes . concat <$> mapM (resources field) configs
    resources field = withObject "config" $ \o -> do
      found <- fromMaybe [] <$> o .:? Key.fromText field
      mapM (withObject "resource" (\resource -> resource .:? "error_state" >>= maybe (pure Nothing) (.:? "details"))) (toList (found :: [Value]))
