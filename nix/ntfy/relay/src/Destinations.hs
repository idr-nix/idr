module Destinations (Destination (..), Delivery (..), deliver) where

import Control.Applicative ((<|>))
import Control.Exception (IOException, catch)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Time (UTCTime, defaultTimeLocale, diffUTCTime, getCurrentTime, parseTimeM)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (hAuthorization, hContentType, hRetryAfter, statusCode, urlEncode)

data Destination
  = Telegram Http.Request Text FilePath
  | Matrix Http.Request Text FilePath
  | Teams (Maybe Http.Request) FilePath

data Delivery = Delivered | Retry (Maybe Int) | Refused

endpoint :: (MonadFail m) => String -> m Http.Request
endpoint url =
  case Http.parseRequest url of
    Just req
      | Http.method req == "GET",
        null (Http.requestHeaders req),
        not (BS.null (Http.host req)),
        '#' `notElem` url ->
          pure req
    _ -> fail "Expected an HTTP(S) endpoint without embedded credentials or a fragment"

instance FromJSON Destination where
  parseJSON = withObject "notification destination" $ \o -> do
    let base = do
          req <- endpoint =<< o .: "baseUrl"
          unless (BS.null (Http.queryString req)) $ fail "Do not include a query string in baseUrl"
          pure req {Http.path = BS.dropWhileEnd (== '/') (Http.path req)}
    kind <- o .: "kind"
    case kind :: Text of
      "telegram" -> Telegram <$> base <*> o .: "chatId" <*> o .: "tokenFile"
      "matrix" -> Matrix <$> base <*> o .: "roomId" <*> o .: "tokenFile"
      "teams" -> do
        url <- o .:? "webhookFile"
        path <- o .:? "webhookPathFile"
        case (url, path) of
          (Just file, Nothing) -> pure (Teams Nothing file)
          (Nothing, Just file) -> (\req -> Teams (Just req) file) <$> base
          _ -> fail "Select one Teams webhook source"
      _ -> fail "Unknown notification destination"

credential :: FilePath -> IO BS.ByteString
credential file = do
  value <- BS.dropWhileEnd (`elem` ['\r', '\n']) <$> BS.readFile file
  when (BS.null value || BS.any (\c -> c <= ' ' || c >= '\DEL') value) $ fail "Invalid relay credential"
  pure value

clip :: Int -> Text -> Text
clip limit text
  | T.compareLength text limit == GT = T.take (limit - 1) text <> "…"
  | otherwise = text

-- Teams limits the whole card to 28 KB. Matrix needs space in its 64 KiB
-- event for server metadata and signatures. Clip only on character boundaries.
bounded :: Int64 -> (Text -> Value) -> Text -> BL.ByteString
bounded limit render message
  | BL.length full <= limit = full
  | otherwise = fit 0 (T.length prefix)
  where
    prefix = T.take (fromIntegral limit) message
    full = encode (render prefix)
    shortened n = encode (render (T.take n prefix <> "…"))
    fit low high
      | low + 1 >= high = shortened low
      | BL.length (shortened mid) <= limit = fit mid high
      | otherwise = fit low mid
      where
        mid = (low + high) `div` 2

card :: Text -> Value
card text =
  let run = object ["type" .= String "TextRun", "text" .= text]
      block = object ["type" .= String "RichTextBlock", "inlines" .= [run]]
      content = object ["type" .= String "AdaptiveCard", "version" .= String "1.2", "body" .= [block]]
      item = object ["contentType" .= String "application/vnd.microsoft.card.adaptive", "contentUrl" .= Null, "content" .= content]
   in object ["type" .= String "message", "attachments" .= [item]]

request :: Destination -> Text -> Text -> IO Http.Request
request destination transaction message =
  case destination of
    Telegram base chat file -> do
      token <- credential file
      when (BS.any (`elem` ("/?#%\\" :: String)) token) $ fail "Invalid Telegram token"
      let payload = object ["chat_id" .= chat, "text" .= clip 4096 message, "link_preview_options" .= object ["is_disabled" .= True]]
      pure base {Http.method = "POST", Http.path = Http.path base <> "/bot" <> token <> "/sendMessage", Http.requestBody = Http.RequestBodyLBS (encode payload)}
    Matrix base room file -> do
      token <- credential file
      let segment = urlEncode True . encodeUtf8
          path = "/_matrix/client/v3/rooms/" <> segment room <> "/send/m.room.message/" <> segment transaction
          event text = object ["msgtype" .= String "m.text", "body" .= text, "m.mentions" .= object []]
      pure
        base
          { Http.method = "PUT",
            Http.path = Http.path base <> path,
            Http.requestHeaders = [(hAuthorization, "Bearer " <> token)],
            Http.requestBody = Http.RequestBodyLBS (bounded 49152 event message)
          }
    Teams host file -> do
      url <- credential file
      req <- case host of
        Nothing -> endpoint (BS.unpack url)
        Just base -> do
          unless (BS.isPrefixOf "/" url && not (BS.isPrefixOf "//" url || BS.elem '#' url)) $ fail "Invalid Teams path"
          let (path, query) = BS.break (== '?') url
          pure base {Http.path = Http.path base <> path, Http.queryString = query}
      pure req {Http.method = "POST", Http.requestBody = Http.RequestBodyLBS (bounded 28000 card message)}

retryAfter :: UTCTime -> BS.ByteString -> Maybe Integer
retryAfter now value = case BS.readInteger value of
  Just (seconds, rest) | BS.null rest -> Just seconds
  _ -> do
    date <- parseTimeM True defaultTimeLocale "%a, %d %b %Y %T GMT" (BS.unpack value)
    pure (ceiling (diffUTCTime date now))

result :: Destination -> Http.Response Http.BodyReader -> IO Delivery
result destination response = do
  bytes <- Http.brReadSome (Http.responseBody response) 65536
  now <- getCurrentTime
  let status = statusCode (Http.responseStatus response)
      doc = decode bytes
      field key = doc >>= parseMaybe (.: key)
      header = lookup hRetryAfter (Http.responseHeaders response) >>= retryAfter now
      hinted = case destination of
        Telegram {} -> field "parameters" >>= parseMaybe (.: "retry_after")
        Matrix {} -> (\ms -> (ms + 999) `div` 1000) <$> field "retry_after_ms"
        Teams {} -> Nothing
      delay = fromInteger . max 1 . min 86400 <$> (header <|> hinted)
      failure :: Int -> Delivery
      failure code
        | code >= 500 || code `elem` [401, 403, 404, 408, 425, 429] = Retry delay
        | otherwise = Refused
  pure $ case destination of
    _ | status < 200 || status >= 300 -> failure status
    Telegram {} -> case field "ok" of
      Just True -> Delivered
      Just False -> maybe (Retry delay) failure (field "error_code")
      Nothing -> Retry delay
    Matrix {} -> case field "event_id" of
      Just ident | not (T.null ident) -> Delivered
      _ -> Retry delay
    -- Some Teams connectors report rate limiting in an HTTP 200 response.
    Teams {}
      | BS.isInfixOf "Microsoft Teams endpoint returned HTTP error 429" (BL.toStrict bytes) -> Retry delay
      | otherwise -> Delivered

deliver :: Http.Manager -> Destination -> Text -> Text -> IO Delivery
deliver manager destination transaction message =
  -- Exceptions can contain the complete Telegram or Teams request URL.
  (send `catch` \(_ :: Http.HttpException) -> pure (Retry Nothing))
    `catch` \(_ :: IOException) -> pure (Retry Nothing)
  where
    send = do
      base <- request destination transaction message
      let req =
            base
              { Http.requestHeaders = (hContentType, "application/json") : Http.requestHeaders base,
                Http.redirectCount = 0,
                Http.checkResponse = \_ _ -> pure (),
                Http.responseTimeout = Http.responseTimeoutMicro 15000000
              }
      Http.withResponse req manager (result destination)
