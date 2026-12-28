module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, mapConcurrently_)
import Control.Concurrent.QSem
import Control.Exception (bracket_)
import Control.Monad (unless, void, when)
import Cursor qualified
import Data.Aeson
import Data.ByteString.Char8 qualified as BS
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Destinations
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (limitDescriptors, tryChild)
import Metrics
import Network.HTTP.Client qualified as Http
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (hAuthorization, statusCode)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitSuccess))
import System.Timeout (timeout)

data Route = Route {topic :: Text, destination :: Destination}

data Settings = Settings
  { url :: String,
    token :: Maybe FilePath,
    scope :: Text,
    state :: FilePath,
    database :: Maybe FilePath,
    metrics :: Maybe FilePath,
    check :: [String],
    routes :: Map Text Route
  }

instance FromJSON Settings where
  parseJSON = withObject "relay" $ \o -> do
    let route = withObject "route" $ \r -> Route <$> r .: "topic" <*> r .: "destination"
    Settings
      <$> o .: "url"
      <*> o .:? "token"
      <*> o .:? "scope" .!= "ntfy"
      <*> o .: "state"
      <*> o .:? "database"
      <*> o .:? "metrics"
      <*> o .:? "check" .!= []
      <*> (o .: "routes" >>= traverse route)

data Event = Open Integer | Keepalive | Message Text Integer Text Text | Other

instance FromJSON Event where
  parseJSON = withObject "ntfy event" $ \o -> do
    event <- o .: "event"
    case event :: Text of
      "open" -> Open <$> o .: "time"
      "keepalive" -> pure Keepalive
      "message" -> do
        title <- o .:? "title" .!= ""
        body <- o .:? "message" .!= ""
        click <- o .:? "click" .!= ""
        file <- o .:? "attachment" >>= maybe (pure "") (.: "url")
        let display = T.intercalate "\n" (filter (not . T.null) [title, body, click, file])
        Message <$> o .: "id" <*> o .: "time" <*> o .: "topic" <*> pure display
      _ -> pure Other

sleep :: Int -> IO ()
sleep seconds = threadDelay (1000000 * seconds)

-- A slow or rate-limited destination only holds its own subscription.
-- Even a rejected message advances the cursor, so it cannot poison the queue.
forward :: QSem -> Http.Manager -> IORef Stats -> Destination -> Text -> Text -> IO ()
forward slots manager ref target tx display = do
  start <- clock
  change ref $ \s -> s {pending = start}
  let attempt backoff = do
        (outcome, duration) <- bracket_ (waitQSem slots) (signalQSem slots) $ do
          before <- getMonotonicTime
          response <- timeout 30000000 (deliver manager target tx display)
          elapsed <- subtract before <$> getMonotonicTime
          pure (maybe (Retry Nothing) id response, elapsed)
        change ref $ \s -> s {attempts = s.attempts + 1, elapsed = duration, total = s.total + duration}
        case outcome of
          Delivered -> do
            now <- clock
            change ref $ \s -> s {succeeded = now}
          Refused -> change ref $ \s -> s {refused = s.refused + 1, dropped = s.dropped + 1}
          Retry hint -> do
            change ref $ \s -> s {failures = s.failures + 1}
            sleep (maybe backoff (max backoff) hint)
            attempt (min 120 (2 * backoff))
  attempt 1

-- A broken stream can end midway through a UTF-8 sequence. Decode only
-- complete newline-delimited records.
stream :: Http.BodyReader -> (Event -> IO ()) -> IO ()
stream body consume = receive 0 []
  where
    receive bytes chunks =
      timeout 120000000 (Http.brRead body) >>= \case
        Just next | not (BS.null next) -> split bytes chunks next
        _ -> pure ()
    split bytes chunks input = do
      let (fragment, rest) = BS.break (== '\n') input
          size = bytes + BS.length fragment
      when (size > 16777216) $ fail "Oversized ntfy event"
      if BS.null rest
        then receive size (fragment : chunks)
        else do
          event <- either fail pure (eitherDecodeStrict' (BS.concat (reverse (fragment : chunks))))
          consume event
          split 0 [] (BS.tail rest)

subscribe :: Settings -> Http.Manager -> QSem -> Cursor.Store -> Text -> Route -> IORef Stats -> IO ()
subscribe config manager slots storage name route ref = do
  initialTime <- clock
  let key = name <> ":" <> route.topic
      -- Once the destination has accepted the message, retry only its
      -- checkpoint. Reconnecting here would send the same message again.
      checkpoint next backoff =
        trySync (Cursor.save storage key next) >>= \case
          Right () -> pure ()
          Left _ -> do
            when (backoff == 1) $ logLine ("Retrying relay checkpoint for " <> T.unpack name)
            sleep backoff
            checkpoint next (min 60 (2 * backoff))
      receive request cursor = Http.withResponse request manager $ \response -> do
        unless (statusCode (Http.responseStatus response) == 200) $ fail "ntfy subscription unavailable"
        position <- newIORef cursor
        replay <- newIORef Nothing
        stream (Http.responseBody response) $ \case
          Open at -> do
            writeIORef replay (Just at)
            change ref $ \s -> s {disconnected = 0}
          Keepalive -> writeIORef replay Nothing
          Message ident time topic display -> do
            unless (topic == route.topic) $ fail "Unexpected ntfy topic"
            previous <- readIORef position
            unless (Map.member ident previous.seen) $ do
              let tx = config.scope <> ":" <> key <> ":" <> ident
              forward slots manager ref route.destination tx display
              boundary <- readIORef replay
              let next = Cursor.remember previous boundary time ident
              checkpoint next 1
              writeIORef position next
              change ref $ \s -> s {pending = 0}
          Other -> pure ()
      listen = do
        cursor <- Cursor.load storage key initialTime
        endpoint <- Http.parseRequest (config.url <> "/" <> T.unpack route.topic <> "/json?since=" <> show cursor.since)
        headers <- case config.token of
          Nothing -> pure []
          Just path -> do
            value <- BS.dropWhileEnd (\c -> c == '\n' || c == '\r') <$> BS.readFile path
            when (BS.null value || BS.any (<= ' ') value) $ fail "Invalid ntfy relay token"
            pure [(hAuthorization, "Bearer " <> value)]
        receive endpoint {Http.requestHeaders = headers, Http.redirectCount = 0} cursor
      reconnect backoff = do
        -- Transport and DB exceptions can include credentials.
        void (trySync listen)
        now <- clock
        prior <- readIORef ref
        let first = prior.disconnected == 0
        when (first || backoff == 1) $ logLine ("Reconnecting ntfy relay " <> T.unpack name)
        when first $ change ref $ \s -> s {disconnected = now, pending = 0}
        let delay = if first then 1 else backoff
        sleep delay
        reconnect (min 60 (2 * delay))
  reconnect 1

run :: Settings -> IO ()
run config = do
  limitDescriptors
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy tlsManagerSettings)
  slots <- newQSem 16
  storage <- Cursor.store config.state config.database
  counters <- traverse (const initial) config.routes
  let awaitRoutes = case config.check of
        [] -> pure ()
        cmd : args -> do
          (status, _, _) <- tryChild cmd args ""
          unless (status == ExitSuccess) $ sleep 3 >> awaitRoutes
      workers = awaitRoutes >> mapConcurrently_ (\(name, route) -> subscribe config manager slots storage name route (counters Map.! name)) (Map.toList config.routes)
  case config.metrics of
    Nothing -> workers
    Just file -> concurrently_ workers (report file counters)

main :: IO ()
main = do
  let readSettings path = either fail pure =<< eitherDecodeFileStrict' path
  getArgs >>= \case
    ["--check", path] -> void (readSettings path :: IO Settings)
    [path] -> readSettings path >>= run
    _ -> fail "usage: idr-ntfy-relay [--check] SETTINGS"
