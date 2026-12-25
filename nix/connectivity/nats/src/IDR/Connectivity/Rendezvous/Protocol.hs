-- The part of the NATS client protocol that exchanging messages needs, without
-- headers, replies or JetStream.
module IDR.Connectivity.Rendezvous.Protocol
  ( Subject,
    subject,
    subjectBytes,
    Sid,
    Line (..),
    Info (..),
    parseLine,
    Login (..),
    connect,
    subscribe,
    unsubscribe,
    publish,
    ping,
    pong,
  )
where

import Control.Monad (guard)
import Data.Aeson (FromJSON (..), decodeStrict, encode, object, withObject, (.!=), (.:?), (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, byteString, intDec, lazyByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)

-- A subject without wildcards, whitespace or line breaks, so that it cannot
-- add to the command it is written into.
newtype Subject = Subject {subjectBytes :: ByteString}
  deriving (Eq, Ord)

subject :: ByteString -> Maybe Subject
subject name = do
  token <- BS.stripPrefix "idr.connectivity." name
  guard (not (BS.null token) && BS.length token <= 128 && B8.all allowed token)
  pure (Subject name)
  where
    allowed c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-' || c == '_'

type Sid = Int

data Line
  = Info Info
  | -- The length of the payload that follows.
    Message ByteString Sid Int
  | Ping
  | Pong
  | Ok
  | Error ByteString

data Info = ServerInfo {maxPayload :: Maybe Int, offersTls :: Bool}

instance FromJSON Info where
  parseJSON = withObject "INFO" $ \o -> do
    limit <- o .:? "max_payload"
    required <- o .:? "tls_required" .!= False
    available <- o .:? "tls_available" .!= False
    pure (ServerInfo limit (required || available))

-- A line without its line break.
parseLine :: ByteString -> Maybe Line
parseLine line = case BS.drop 1 <$> B8.break (== ' ') line of
  ("INFO", info) -> Info <$> decodeStrict info
  ("MSG", arguments) -> case B8.words arguments of
    [name, sid, size] -> Message name <$> number sid <*> number size
    [name, sid, _reply, size] -> Message name <$> number sid <*> number size
    _ -> Nothing
  ("PING", _) -> Just Ping
  ("PONG", _) -> Just Pong
  ("+OK", _) -> Just Ok
  ("-ERR", message) -> Just (Error message)
  _ -> Nothing

number :: ByteString -> Maybe Int
number digits = do
  guard (BS.length digits <= 9 && B8.all isDigit digits)
  fst <$> B8.readInt digits

data Login = Login {user, password :: Text}
  deriving (Eq)

connect :: Login -> Builder
connect login = "CONNECT " <> lazyByteString (encode options) <> "\r\n"
  where
    options =
      object
        [ "user" .= login.user,
          "pass" .= login.password,
          "name" .= ("idr-rendezvous" :: Text),
          "lang" .= ("haskell" :: Text),
          "version" .= ("0.1.0" :: Text),
          "protocol" .= (1 :: Int),
          "tls_required" .= True,
          "verbose" .= False,
          "pedantic" .= False,
          "echo" .= False,
          "headers" .= False
        ]

subscribe :: Subject -> Sid -> Builder
subscribe (Subject name) sid = "SUB " <> byteString name <> " " <> intDec sid <> "\r\n"

unsubscribe :: Sid -> Builder
unsubscribe sid = "UNSUB " <> intDec sid <> "\r\n"

publish :: Subject -> ByteString -> Builder
publish (Subject name) payload =
  "PUB " <> byteString name <> " " <> intDec (BS.length payload) <> "\r\n" <> byteString payload <> "\r\n"

ping, pong :: Builder
ping = "PING\r\n"
pong = "PONG\r\n"
