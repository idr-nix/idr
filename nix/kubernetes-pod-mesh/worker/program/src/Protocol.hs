{-# LANGUAGE OverloadedStrings #-}

-- The local sockets between the CNI plugin, the manager and the host helper.
-- One request per connection, in sequential packets that carry descriptors.
module Protocol where

import Control.Exception (bracket, bracketOnError, onException, throwIO)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.Bits ((.&.), (.|.))
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.Log (describe, trySync)
import Linux (memoryFile)
import Network.Socket
import Network.Socket.ByteString (recvMsg, sendMsg)
import System.IO (SeekMode (AbsoluteSeek), hClose)
import System.Posix.IO (closeFd, dup, fdSeek, fdToHandle)
import System.Posix.Types (Fd)
import System.Timeout (timeout)

data Sandbox = Sandbox
  { sandbox :: Text,
    podUID :: Text,
    namespace :: Text,
    podName :: Text,
    template :: Text,
    label :: Text
  }
  deriving (Eq, Show, Generic)

instance FromJSON Sandbox

instance ToJSON Sandbox

-- A volume of the Pod mesh driver, in kubelet's directory of the Pod.
data Volume = Volume {pod :: Text, volume :: Text}
  deriving (Eq, Ord, Show, Generic)

instance FromJSON Volume

instance ToJSON Volume

-- A file that kubelet mounts from a Secret.
data Mounted = Mounted {pod :: Text, plugin :: Text, volume :: Text}
  deriving (Eq, Ord, Show, Generic)

instance FromJSON Mounted

instance ToJSON Mounted

newtype Bytes = Bytes B.ByteString deriving (Eq)

instance ToJSON Bytes where toJSON (Bytes b) = String (T.decodeLatin1 (Base64.encode b))

instance FromJSON Bytes where
  parseJSON = withText "base64" (either fail (pure . Bytes) . Base64.decode . T.encodeUtf8)

-- What the manager may ask of host root. There is no general command.
data HostRequest
  = Attach Sandbox
  | Detach Text
  | Readiness Text Text
  | Records
  | View Text
  | Watch
  | Listen Text
  | -- In the namespace whose descriptor comes with it.
    Connect Bool
  | DialRuntime
  | Identity
  | -- Files by path. With a sandbox, its CA bundle joins them.
    Project Volume (Map Text Bytes) (Maybe Text)
  | Adopt Text Text
  | Plugins
  | Generation
  | Chained
  | Clear Volume
  | ReadMounted Mounted Text
  | WatchMounted Mounted
  deriving (Generic)

instance FromJSON HostRequest

instance ToJSON HostRequest

-- What the worker may ask of the manager, and, for the first one, of the helper.
newtype Release = Release {released :: Text} deriving (Generic)

instance FromJSON Release

instance ToJSON Release

data Add = Add {sandbox :: Text, podUID :: Text, namespace :: Text, podName :: Text, marker :: Text}
  deriving (Generic)

instance FromJSON Add

instance ToJSON Add

-- What host root may ask of the manager.
data Control
  = Supply {suppliedTemplate :: Text, suppliedCredential :: Text, suppliedGeneration :: Text, value :: Bytes}
  | Settle Int
  | Certify Text Text
  deriving (Generic)

instance FromJSON Control

instance ToJSON Control

-- A packet has to fit the socket's buffer. The list of all sandboxes, or the
-- peers of one, can be longer and then travels in a file of its own.
maxPacket, maxBody :: Int
maxPacket = 64 * 1024
maxBody = 32 * 1024 * 1024

enclosed :: B.ByteString
enclosed = "enclosed"

closeOnExec :: MsgFlag
closeOnExec = 0x40000000

send :: (ToJSON a) => Socket -> a -> [Fd] -> IO ()
send sock body fds = do
  let bytes = BL.toStrict (encode body)
      packet content given = do
        sent <- sendMsg sock (SockAddrUnix "") [content] [encodeCmsg given | not (null given)] mempty
        unless (sent == B.length content) (fail "Short local message")
  when (B.length bytes > maxBody) (fail "Local message too large")
  if B.length bytes <= maxPacket
    then packet bytes fds
    else bracket memoryFile closeFd $ \file -> do
      copy <- dup file
      bracket (fdToHandle copy) hClose (`B.hPut` bytes)
      _ <- fdSeek file AbsoluteSeek 0
      packet enclosed (file : fds)

receive :: (FromJSON a) => Socket -> IO (a, [Fd])
receive sock = do
  (_, bytes, control, flags) <- recvMsg sock maxPacket 256 closeOnExec
  let fds = concat [found | c <- control, Just found <- [decodeCmsg c :: Maybe [Fd]]]
      truncated = flags .&. (MSG_TRUNC .|. MSG_CTRUNC) /= mempty
      orClose held action = action `onException` mapM_ closeFd held
  orClose fds $ do
    when (B.null bytes) (fail "The other side closed the local socket")
    when truncated (fail "Truncated local message")
  (content, given) <- case fds of
    -- The handle owns the file and closes it.
    file : rest | bytes == enclosed -> do
      content <- orClose rest (bracket (fdToHandle file `onException` closeFd file) hClose (`B.hGet` (maxBody + 1)))
      pure (content, rest)
    _ -> pure (bytes, fds)
  orClose given $ do
    when (B.length content > maxBody) (fail "Local message too large")
    body <- either fail pure (eitherDecodeStrict' content)
    pure (body, given)

-- Reply bodies are {"ok": value} or {"error": text}.
serveOne :: (FromJSON a, ToJSON b) => Int -> Socket -> (a -> [Fd] -> IO (b, [Fd])) -> IO ()
serveOne seconds conn run = do
  first <- timeout 10000000 (receive conn) >>= maybe (fail "The local caller sent no request") pure
  let (request, given) = first
  result <- trySync (within seconds (run request given))
  mapM_ closeFd given
  case result of
    Left err -> send conn (object ["error" .= describe err]) [] >> throwIO err
    Right (value, fds) -> do
      sent <- trySync (send conn (object ["ok" .= value]) fds)
      mapM_ closeFd fds
      either throwIO pure sent

within :: Int -> IO a -> IO a
within seconds action = timeout (seconds * 1000000) action >>= maybe (fail ("No result within " ++ show seconds ++ " seconds")) pure

callWith :: (ToJSON a, FromJSON b) => Int -> FilePath -> a -> [Fd] -> IO (b, [Fd])
callWith seconds path request fds =
  within seconds . bracket (socket AF_UNIX SeqPacket defaultProtocol) close $ \sock -> do
    connect sock (SockAddrUnix path)
    send sock request fds
    (reply, received) <- receive sock
    flip onException (mapM_ closeFd received) $ do
      let parse = withObject "reply" $ \o -> do
            failed <- o .:? "error"
            case failed of
              Just message -> pure (Left (T.unpack message))
              Nothing -> Right <$> o .: "ok"
      value <- either fail (either fail pure) (parseEither parse reply)
      pure (value, received)

call :: (ToJSON a, FromJSON b) => Int -> FilePath -> a -> IO b
call seconds path request = do
  (value, fds) <- callWith seconds path request []
  mapM_ closeFd fds
  pure value

-- Accepts forever. The peer's host UID decides before anything is read.
accepting :: Socket -> (Integer -> Bool) -> (Socket -> IO ()) -> (IO () -> IO ()) -> IO ()
accepting listener allowed handle spawn = loop
  where
    loop = do
      bracketOnError (accept listener) (close . fst) $ \(conn, _) -> do
        (_, uid, _) <- getPeerCredential conn
        if maybe False (allowed . toInteger) uid
          then spawn (handle conn)
          else close conn
      loop

command :: (ToJSON a) => Int -> FilePath -> a -> [Fd] -> IO ()
command seconds path request fds = do
  (_, received) <- callWith seconds path request fds :: IO (Value, [Fd])
  mapM_ closeFd received
