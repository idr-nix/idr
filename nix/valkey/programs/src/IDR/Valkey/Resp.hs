-- One connection to a Valkey server or Sentinel, over its Unix socket or
-- TCP, and commands with a deadline each. Replies are RESP2's, parsed by
-- hedis' parser; nothing here pools or retries.
module IDR.Valkey.Resp
  ( Connection,
    Target (..),
    Login (..),
    Reply (..),
    with,
    command,
    command_,
    bulk,
    bulks,
    fields,
    report,
    info,
    ValkeyError (..),
    describeReply,
  )
where

import Control.Exception (Exception, bracket, throwIO)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Database.Redis.ConnectionContext qualified as CC
import Database.Redis.Protocol (Reply (..), renderRequest, reply)
import Scanner qualified
import System.Timeout (timeout)

data Target = Socket FilePath | Tcp String Int
  deriving (Show)

data Login = Login ByteString ByteString | NoLogin

data Connection = Connection CC.ConnectionContext (IORef ByteString)

newtype ValkeyError = ValkeyError String deriving (Show)

instance Exception ValkeyError

-- Connects and logs in within the seconds given, for the action, and
-- disconnects after it.
with :: Int -> Target -> Login -> (Connection -> IO a) -> IO a
with seconds target login = bracket open (\(Connection context _) -> CC.disconnect context)
  where
    open = do
      result <- timeout (seconds * 1000000) $ do
        context <- case target of
          Socket path -> CC.connect (CC.ConnectAddrUnixSocket path) (Just (seconds * 1000000)) Nothing
          Tcp host port -> CC.connect (CC.ConnectAddrHostPort host (fromIntegral port)) (Just (seconds * 1000000)) Nothing
        connection <- Connection context <$> newIORef BS.empty
        case login of
          NoLogin -> pure ()
          Login user password -> do
            answer <- exchange connection ["AUTH", user, password]
            case answer of
              Error e -> CC.disconnect context >> throwIO (ValkeyError ("login as " <> BC.unpack user <> " refused: " <> BC.unpack e))
              _ -> pure ()
        pure connection
      maybe (throwIO (ValkeyError ("no connection to " <> show target))) pure result

-- Sends a command and reads its reply, within the seconds given.
command :: Int -> Connection -> [ByteString] -> IO Reply
command seconds connection request =
  timeout (seconds * 1000000) (exchange connection request)
    >>= maybe (throwIO (ValkeyError ("no reply to " <> BC.unpack (BS.intercalate " " (take 2 request))))) pure

exchange :: Connection -> [ByteString] -> IO Reply
exchange (Connection context leftover) request = do
  CC.send context (renderRequest request)
  CC.flush context
  rest <- readIORef leftover
  -- An empty chunk is the end of the connection, not of the reply.
  let more = do
        chunk <- CC.recv context
        if BS.null chunk then throwIO (ValkeyError "connection closed") else pure chunk
  result <- Scanner.scanWith more reply rest
  case result of
    Scanner.Done remaining r -> writeIORef leftover remaining >> pure r
    Scanner.Fail _ message -> throwIO (ValkeyError ("unreadable reply: " <> message))
    Scanner.More _ -> throwIO (ValkeyError "connection closed")

-- A command whose error is the caller's failure.
command_ :: Int -> Connection -> [ByteString] -> IO Reply
command_ seconds connection request = do
  answer <- command seconds connection request
  case answer of
    Error e -> throwIO (ValkeyError (BC.unpack (BS.intercalate " " (take 2 request)) <> ": " <> BC.unpack e))
    _ -> pure answer

bulk :: Reply -> Maybe ByteString
bulk (Bulk b) = b
bulk (SingleLine s) = Just s
bulk (Integer i) = Just (BC.pack (show i))
bulk _ = Nothing

bulks :: Reply -> [ByteString]
bulks (MultiBulk (Just rs)) = [b | Just b <- map bulk rs]
bulks _ = []

-- A map as RESP2 gives it: keys and values in turn.
fields :: Reply -> [(ByteString, ByteString)]
fields = pairs . bulks
  where
    pairs (k : v : rest) = (k, v) : pairs rest
    pairs _ = []

-- A reply of `key:value` lines, as of INFO and CLUSTER INFO.
report :: Connection -> [ByteString] -> IO (Map ByteString ByteString)
report c request = do
  r <- command_ 10 c request
  pure $ M.fromList [(k, BS.drop 1 v) | l <- BC.lines (maybe "" (BC.filter (/= '\r')) (bulk r)), not ("#" `BS.isPrefixOf` l), let (k, v) = BC.break (== ':') l, not (BS.null v)]

info :: Connection -> [ByteString] -> IO (Map ByteString ByteString)
info c sections = report c ("INFO" : sections)

describeReply :: Reply -> String
describeReply (Error e) = BC.unpack e
describeReply (SingleLine s) = BC.unpack s
describeReply (Integer i) = show i
describeReply (Bulk b) = maybe "(nil)" BC.unpack b
describeReply (MultiBulk m) = maybe "(nil)" (unwords . map describeReply) m
