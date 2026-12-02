-- Client for strongSwan's VICI protocol over its local Unix socket.
module IDR.IPsec.Vici
  ( Connection,
    Rejected,
    Field (..),
    Message,
    withConnection,
    withConnectionIfAvailable,
    request,
    stream,
    atom,
    entries,
    values,
  )
where

import Control.Exception (Exception (displayException), bracket, throwIO, try)
import Control.Monad (when)
import Data.Binary.Get (Get, getByteString, getWord16be, getWord32be, getWord8, isEmpty, lookAhead, runGetOrFail)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as B
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Word (Word8)
import Foreign.C.Error (Errno (..), eCONNREFUSED)
import GHC.IO.Exception (IOException (ioe_errno))
import Network.Socket qualified as Socket
import Network.Socket.ByteString qualified as NSB
import System.IO.Error (isDoesNotExistError)
import System.Timeout (timeout)

newtype Connection = Connection Socket.Socket

type Message = [(ByteString, Field)]

data Field = Atom ByteString | Items [ByteString] | Section Message deriving (Eq)

data Rejected = Rejected ByteString ByteString deriving (Show)

instance Exception Rejected where
  displayException (Rejected operation message) =
    "VICI " ++ BC.unpack operation ++ " failed: " ++ BC.unpack message

socketPath :: FilePath
socketPath = "/run/idr-ipsec/charon.vici"

withConnection :: (Connection -> IO a) -> IO a
withConnection action = withSocket $ \socket -> do
  bounded (Socket.connect socket (Socket.SockAddrUnix socketPath))
  action (Connection socket)

withConnectionIfAvailable :: (Connection -> IO ()) -> IO ()
withConnectionIfAvailable action = withSocket $ \socket -> do
  connected <- try (bounded (Socket.connect socket (Socket.SockAddrUnix socketPath)))
  case connected of
    Left err
      | isDoesNotExistError err || fmap Errno (ioe_errno err) == Just eCONNREFUSED -> pure ()
      | otherwise -> throwIO (err :: IOException)
    Right () -> action (Connection socket)

withSocket :: (Socket.Socket -> IO a) -> IO a
withSocket = bracket (Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol) Socket.close

bounded :: IO a -> IO a
bounded operation = timeout 5000000 operation >>= maybe (fail "VICI socket timed out") pure

atom :: ByteString -> Message -> Maybe ByteString
atom name message = case lookup name message of
  Just (Atom value) -> Just value
  _ -> Nothing

entries :: ByteString -> Message -> Message
entries name message = case lookup name message of
  Just (Section contents) -> contents
  _ -> []

values :: ByteString -> Message -> [ByteString]
values name message = case lookup name message of
  Just (Items contents) -> contents
  _ -> []

request :: Connection -> ByteString -> Message -> IO Message
request connection operation message = do
  send connection 0 operation message
  receive connection >>= response operation

stream :: Connection -> ByteString -> ByteString -> Message -> IO [Message]
stream connection operation event message = do
  subscription 3
  send connection 0 operation message
  (reply, events) <- collect []
  subscription 4
  _ <- response operation reply
  pure events
  where
    subscription kind = do
      send connection kind event []
      receive connection >>= \case
        (5, Nothing, []) -> pure ()
        _ -> fail ("VICI rejected subscription for " ++ BC.unpack event)
    collect seen = receive connection >>= \case
      (7, Just name, contents) | name == event -> collect (contents : seen)
      reply -> pure (reply, reverse seen)

response :: ByteString -> (Word8, Maybe ByteString, Message) -> IO Message
response operation = \case
  (1, Nothing, contents)
    | atom "success" contents == Just "no" ->
        throwIO (Rejected operation (maybe "request rejected" id (atom "errmsg" contents)))
    | otherwise -> pure contents
  (2, Nothing, []) -> throwIO (Rejected operation "unknown command")
  _ -> fail ("Unexpected VICI response to " ++ BC.unpack operation)

-- The transport accepts at most 512 KiB per packet. Names and values have
-- separate width limits inside the message.
maxPacket :: Int
maxPacket = 512 * 1024

send :: Connection -> Word8 -> ByteString -> Message -> IO ()
send (Connection socket) kind name message = do
  payload <- either fail (pure . BL.toStrict . B.toLazyByteString) $ do
    label <- nameBytes name
    body <- fields message
    pure (B.word8 kind <> label <> body)
  when (BS.length payload > maxPacket) (fail "VICI packet exceeds 512 KiB")
  let header = BL.toStrict (B.toLazyByteString (B.word32BE (fromIntegral (BS.length payload))))
  bounded (NSB.sendAll socket (header <> payload))

nameBytes :: ByteString -> Either String B.Builder
nameBytes name
  | BS.null name || BS.length name > 255 || BS.any (\c -> c == 0 || c > 127) name =
      Left "Invalid VICI name"
  | otherwise = Right (B.word8 (fromIntegral (BS.length name)) <> B.byteString name)

valueBytes :: ByteString -> Either String B.Builder
valueBytes value
  | BS.length value > 65535 = Left "VICI value exceeds 65535 bytes"
  | otherwise = Right (B.word16BE (fromIntegral (BS.length value)) <> B.byteString value)

fields :: Message -> Either String B.Builder
fields = fmap mconcat . traverse field
  where
    field (key, value) = do
      label <- nameBytes key
      case value of
        Atom bytes -> ((B.word8 3 <> label) <>) <$> valueBytes bytes
        Items list -> do
          body <- traverse (fmap (B.word8 5 <>) . valueBytes) list
          pure (B.word8 4 <> label <> mconcat body <> B.word8 6)
        Section contents -> do
          body <- fields contents
          pure (B.word8 1 <> label <> body <> B.word8 2)

receive :: Connection -> IO (Word8, Maybe ByteString, Message)
receive (Connection socket) = bounded $ do
  bytes <- receiveBytes 4
  size <- fromIntegral <$> decode getWord32be bytes
  when (size < 1 || size > maxPacket) (fail "Invalid VICI packet size")
  receiveBytes size >>= decode packet
  where
    receiveBytes size = go size []
    go 0 parts = pure (BS.concat (reverse parts))
    go size parts = do
      part <- NSB.recv socket size
      if BS.null part
        then fail "VICI socket closed mid-packet"
        else go (size - BS.length part) (part : parts)
    decode parser bytes = case runGetOrFail parser (BL.fromStrict bytes) of
      Left (_, _, message) -> fail ("Invalid VICI packet: " ++ message)
      Right (rest, _, value)
        | BL.null rest -> pure value
        | otherwise -> fail "Trailing data in a VICI packet"

packet :: Get (Word8, Maybe ByteString, Message)
packet = do
  kind <- getWord8
  name <- if kind == 7 then Just <$> readName else pure Nothing
  contents <- messageFields False
  pure (kind, name, contents)

readName :: Get ByteString
readName = getWord8 >>= getByteString . fromIntegral

readValue :: Get ByteString
readValue = getWord16be >>= getByteString . fromIntegral

messageFields :: Bool -> Get Message
messageFields nested = do
  ended <- isEmpty
  if ended
    then if nested then fail "unclosed section" else pure []
    else getWord8 >>= \case
      2 | nested -> pure []
      1 -> append (Section <$> messageFields True)
      3 -> append (Atom <$> readValue)
      4 -> append (Items <$> readItems)
      _ -> fail "unexpected message element"
  where
    append readField = do
      name <- readName
      value <- readField
      ((name, value) :) <$> messageFields nested
    readItems = lookAhead getWord8 >>= \case
      5 -> getWord8 >> ((:) <$> readValue <*> readItems)
      6 -> getWord8 >> pure []
      _ -> fail "unexpected list element"
