module Main where

import Connection
import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.Async (mapConcurrently, mapConcurrently_, race_)
import Control.Concurrent.QSem
import Control.Concurrent.STM
import Control.Exception (bracket, bracketOnError, catch, mask, onException)
import Control.Monad (forever, unless, void, when)
import Data.Aeson (FromJSON, eitherDecodeFileStrict')
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Database.Redis.Protocol (Reply (..))
import GHC.Generics (Generic)
import MAlonzo.Code.Foreign (accept)
import Network.Socket qualified as N
import Network.Socket.ByteString (sendAll)
import System.Directory (removeFile)
import System.Environment (getArgs)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (isDoesNotExistError)
import System.Posix.Files (setFileMode)
import System.Systemd.Daemon (notifyReady)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Config = Config
  { version :: Int,
    socketPath :: FilePath,
    listenPort :: Maybe Int,
    host :: String,
    port :: Int,
    user :: Text,
    password :: Maybe FilePath,
    localPassword :: Maybe FilePath,
    sentinel :: Maybe Discovery,
    maxConnections :: Int
  }
  deriving (Generic)

instance FromJSON Config

data Discovery = Discovery {port :: Int, primaryName :: Text, voters :: Integer, quorum :: Integer} deriving (Generic)

instance FromJSON Discovery

data Route = Route {generation :: Integer, target :: Maybe N.SockAddr, login :: Maybe ByteString}

readPassword :: FilePath -> IO ByteString
readPassword path = do
  password <- BS.dropWhileEnd (\x -> x == 10 || x == 13) <$> BS.readFile path
  when (BS.null password) (fail "Empty Valkey credential")
  pure password

attempt :: IO a -> IO (Maybe a)
attempt f = (Just <$> f) `catch` (\(_ :: IOError) -> pure Nothing)

resolve :: String -> Int -> IO [N.SockAddr]
resolve host port = do
  let hints = N.defaultHints {N.addrSocketType = N.Stream, N.addrFlags = [N.AI_NUMERICSERV]}
  Set.toList . Set.fromList . map N.addrAddress <$> N.getAddrInfo (Just hints) (Just host) (Just (show port))

withPort :: Int -> N.SockAddr -> N.SockAddr
withPort port = \case
  N.SockAddrInet _ h -> N.SockAddrInet (fromIntegral port) h
  N.SockAddrInet6 _ f h i -> N.SockAddrInet6 (fromIntegral port) f h i
  address -> address

-- Query one voter per distinct mesh address. Only a declared peer may
-- receive a credential, even if a Sentinel advertises another target.
discover :: Config -> IO N.SockAddr
discover cfg = do
  members <- resolve cfg.host cfg.port
  case (cfg.sentinel, members) of
    (Nothing, first : _) -> pure first
    (Just d, _) -> do
      let ask address = attempt $ bounded 2 $ bracket (connect (withPort d.port address)) N.close $ \sock -> do
            answer <- command sock ["SENTINEL", "GET-MASTER-ADDR-BY-NAME", encodeUtf8 d.primaryName]
            case answer of
              MultiBulk (Just [Bulk (Just hostname), Bulk (Just reportedPort)])
                | readMaybe (BC.unpack reportedPort) == Just cfg.port -> pure (BC.unpack hostname)
              _ -> fail "Unknown Valkey primary"
      votes <- catMaybes <$> mapConcurrently ask members
      let total = max d.voters (toInteger (length members))
          counts = Map.fromListWith (+) [(h, 1) | h <- votes]
          eligible n = accept d.quorum n (total - n)
      case Map.keys (Map.filter eligible counts) of
        [h] -> do
          targets <- resolve h cfg.port
          case filter (`elem` members) targets of
            [target] -> pure target
            _ -> fail "Primary is not a ready member"
        _ -> fail "No agreement on the Valkey primary"
    _ -> fail "No ready Valkey service"

verify :: Config -> Maybe ByteString -> N.Socket -> IO ()
verify cfg password sock = do
  when (cfg.user /= "default" || password /= Nothing) $ do
    authenticated <- command sock ["AUTH", encodeUtf8 cfg.user, maybe "" id password]
    unless (authenticated == SingleLine "OK") (fail "Valkey login refused")
  command sock ["ROLE"] >>= \case
    MultiBulk (Just (Bulk (Just "master") : _)) -> pure ()
    _ -> fail "Valkey target is not primary"

-- A new credential takes over only after a successful login. A different
-- primary invalidates the stream, a new password for the same one does not.
monitor :: Config -> TVar Route -> IO ()
monitor cfg route = forever $ do
  previous <- readTVarIO route
  current <- attempt $ bounded 5 $ do
    target <- discover cfg
    let test password = bracket (connect target) N.close $ \s ->
          bounded 2 (verify cfg password s) >> pure (target, password)
    fresh <- attempt (traverse readPassword cfg.password >>= test)
    case fresh of
      Just result -> pure result
      Nothing | Just old <- previous.login -> test (Just old)
      _ -> fail "No usable Valkey primary"
  let destination = fst <$> current
      changed = previous.target /= destination
      next = Route (if changed then previous.generation + 1 else previous.generation) destination (maybe previous.login snd current)
  atomically (writeTVar route next)
  when changed $ hPutStrLn stderr (maybe "Waiting for a Valkey primary" (("Valkey primary " <>) . show) destination)
  threadDelay 1000000

session :: Config -> TVar Route -> N.Socket -> IO ()
session cfg route client = do
  initial <- bounded 5 (traverse readPassword cfg.localPassword >>= authenticate client)
  -- The listener starts before mesh discovery. Let an early client wait for
  -- the first poll without advertising an unverified address.
  ready <- timeout 5000000 $ atomically $ do
    active <- readTVar route
    case active.target of
      Nothing -> retry
      Just address -> pure (active, address)
  case ready of
    Nothing -> sendAll client "-TRYAGAIN No verified Valkey primary\r\n"
    Just (active, address) -> do
      let changed = atomically $ readTVar route >>= \r -> check (active.generation /= r.generation)
      race_ changed $ bracket (connect address) N.close $ \server -> do
        bounded 3 (verify cfg active.login server)
        relay client server initial

listenOn :: N.SockAddr -> IO N.Socket
listenOn addr = bracketOnError (N.socket (family addr) N.Stream 0) N.close $ \s -> do
  case addr of
    N.SockAddrUnix path -> removeFile path `catch` \e -> unless (isDoesNotExistError e) (ioError e)
    N.SockAddrInet6 {} -> N.setSocketOption s N.IPv6Only 1 >> N.setSocketOption s N.ReuseAddr 1
    _ -> N.setSocketOption s N.ReuseAddr 1
  N.bind s addr
  case addr of
    N.SockAddrUnix path -> setFileMode path 0o660
    _ -> pure ()
  N.listen s 128
  pure s

serve :: Config -> TVar Route -> QSem -> N.Socket -> IO ()
serve cfg route slots listener = forever $ mask $ \restore -> do
  (client, _) <- N.accept listener
  waitQSem slots `onException` N.close client
  let release = N.close client >> signalQSem slots
  void (forkFinally (restore (session cfg route client)) (const release)) `onException` release

main :: IO ()
main = do
  [path] <- getArgs
  cfg <- eitherDecodeFileStrict' path >>= either fail pure
  unless (cfg.version == 1) (fail "Unknown Valkey proxy configuration")
  let addresses =
        N.SockAddrUnix cfg.socketPath : case cfg.listenPort of
          Nothing -> []
          Just p ->
            [ N.SockAddrInet (fromIntegral p) (N.tupleToHostAddress (127, 0, 0, 1)),
              N.SockAddrInet6 (fromIntegral p) 0 (0, 0, 0, 1) 0
            ]
  sockets <- mapM listenOn addresses
  route <- newTVarIO (Route 0 Nothing Nothing)
  slots <- newQSem cfg.maxConnections
  void notifyReady
  race_ (monitor cfg route) (mapConcurrently_ (serve cfg route slots) sockets)
