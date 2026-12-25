-- A verified TLS connection to a NATS server, read by lines and lengths.
module IDR.Connectivity.Rendezvous.Connection
  ( Server (..),
    Failure (..),
    Connection,
    serverPayload,
    trust,
    withConnection,
    send,
    receiveLine,
    receiveExactly,
    discard,
    limited,
  )
where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception
  ( Exception,
    Handler (..),
    IOException,
    bracket,
    bracketOnError,
    catches,
    evaluate,
    throwIO,
    try,
  )
import Control.Monad (unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Function (on)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (groupBy, sortOn, transpose)
import Data.Text (Text)
import Data.Word (Word16)
import Data.X509.CertificateStore (CertificateStore, listCertificates, readCertificateStore)
import IDR.Connectivity.Rendezvous.Protocol (Info (..), Line (Info), parseLine)
import Network.Socket
import Network.Socket.ByteString qualified as Socket
import Network.TLS hiding (HostName)
import System.Timeout (timeout)
import System.X509 (getSystemCertificateStore)

data Server = Server
  { -- | Dialled, and verified against the certificate.
    domain :: String,
    port :: Word16,
    -- | The server's users are @<group>-a@ and @<group>-b@, so that it accepts
    -- two passwords during a rotation.
    group :: Text,
    -- | PEM certificates to trust in place of the system's.
    trustedCa :: Maybe FilePath,
    passwordFile :: FilePath,
    -- | May be missing or empty.
    previousPasswordFile :: Maybe FilePath,
    -- | Start TLS before the server's first message, as a server with
    -- @handshake_first@ expects.
    tlsFirst :: Bool
  }

-- Carries nothing from the server or the files, so it is safe to report.
data Failure
  = Password
  | Authority
  | Resolve
  | Dial
  | Timeout
  | Tls
  | Certificate
  | Auth
  | Refused
  | Protocol
  | Stale
  | Closed
  deriving (Eq, Show, Enum, Bounded)

instance Exception Failure

data Connection = Connection
  { context :: Context,
    leftover :: IORef ByteString,
    -- The largest payload that the server said it accepts when connecting.
    serverPayload :: Maybe Int
  }

-- The certificates to trust, parsed. A slow machine takes longer to parse the
-- system's than a server waits for a handshake, so nothing is left to do then.
trust :: Server -> IO CertificateStore
trust server = do
  store <- maybe (Just <$> getSystemCertificateStore) readCertificateStore server.trustedCa `orFail` Authority
  case store of
    Just roots | not (null (listCertificates roots)) -> roots <$ evaluate (length (listCertificates roots))
    _ -> throwIO Authority

withConnection :: Server -> CertificateStore -> (Connection -> IO a) -> IO a
withConnection server store use =
  bracket (dial server.domain server.port) close $ \sock -> translated $ do
    early <- if server.tlsFirst then pure Nothing else Just <$> limited 10 (plainInfo sock)
    context <- contextNew sock (parameters server.domain store)
    limited 10 (handshake context)
    leftover <- newIORef BS.empty
    info <- maybe (limited 10 (receiveInfo (recvData context) leftover)) pure early
    use (Connection context leftover info.maxPayload)
  where
    -- The server speaks TLS only after this line. Whatever follows it already
    -- was not protected and must not be taken for the server's.
    plainInfo sock = do
      leftover <- newIORef BS.empty
      info <- receiveInfo (Socket.recv sock 4096) leftover
      rest <- readIORef leftover
      unless (BS.null rest) $ throwIO Protocol
      unless info.offersTls $ throwIO Tls
      pure info
    receiveInfo refill leftover =
      parseLine <$> lineFrom refill leftover >>= \case
        Just (Info info) -> pure info
        _ -> throwIO Protocol

parameters :: HostName -> CertificateStore -> ClientParams
parameters name store =
  defaults
    { -- SNI carries names only.
      clientUseServerNameIndication = not (numeric name),
      clientWantTicket = False,
      clientShared = (clientShared defaults) {sharedCAStore = store}
    }
  where
    defaults = defaultParamsClient name BS.empty
    numeric host = ':' `elem` host || all (`elem` ("0123456789." :: String)) host

orFail :: IO a -> Failure -> IO a
orFail action failure = action `catches` [Handler (\(_ :: IOException) -> throwIO failure)]

translated :: IO a -> IO a
translated action =
  action
    `catches` [ Handler (\(_ :: IOException) -> throwIO Closed),
                Handler (throwIO . fromTls)
              ]
  where
    fromTls = \case
      HandshakeFailed (Error_Protocol _ alert)
        | alert `elem` [BadCertificate, CertificateExpired, CertificateRevoked, CertificateRequired, CertificateUnknown, UnknownCa] -> Certificate
      HandshakeFailed _ -> Tls
      _ -> Closed

dial :: HostName -> Word16 -> IO Socket
dial name to = resolve >>= attempt . take 8 . alternating
  where
    -- A resolver can hold a thread in libc beyond any timeout, so leave it
    -- behind instead of waiting for it.
    resolve = do
      answer <- newEmptyMVar
      let hints = defaultHints {addrSocketType = Stream, addrFlags = [AI_NUMERICSERV]}
          query = getAddrInfo (Just hints) (Just name) (Just (show to))
      void $ forkIO (try @IOException query >>= putMVar answer)
      timeout 10_000_000 (takeMVar answer) >>= \case
        Just (Right addresses) -> pure addresses
        _ -> throwIO Resolve
    -- One family without connectivity must not hold up the other for more than
    -- one attempt at a time.
    alternating addresses =
      concat . transpose . groupBy ((==) `on` addrFamily) $
        sortOn ((/= fmap addrFamily (firstOf addresses)) . Just . addrFamily) addresses
    firstOf = \case
      [] -> Nothing
      first : _ -> Just first
    attempt = \case
      [] -> throwIO Dial
      address : rest -> try @IOException (timeout 4_000_000 (open address)) >>= either (const (attempt rest)) (maybe (attempt rest) pure)
    open address = bracketOnError (openSocket address) close $ \sock -> do
      setSocketOption sock NoDelay 1
      connect sock (addrAddress address)
      pure sock

limited :: Int -> IO a -> IO a
limited seconds action = timeout (seconds * 1_000_000) action >>= maybe (throwIO Timeout) pure

-- A peer that stops reading must not hold up the connection's end.
send :: Connection -> Builder -> IO ()
send connection = limited 20 . sendData connection.context . toLazyByteString

receiveLine :: Connection -> IO ByteString
receiveLine connection = lineFrom (recvData connection.context) connection.leftover

lineFrom :: IO ByteString -> IORef ByteString -> IO ByteString
lineFrom refill leftover = go [] 0
  where
    go chunks size = do
      chunk <- nextChunk refill leftover
      let (part, rest) = B8.break (== '\n') chunk
          size' = size + BS.length part
      when (size' > maximumLine) $ throwIO Protocol
      if BS.null rest
        then go (part : chunks) size'
        else do
          writeIORef leftover (BS.drop 1 rest)
          let line = BS.concat (reverse (part : chunks))
          maybe (throwIO Protocol) pure (BS.stripSuffix "\r" line)
    -- INFO is the longest. It lists the addresses of a cluster.
    maximumLine = 65_536

nextChunk :: IO ByteString -> IORef ByteString -> IO ByteString
nextChunk refill leftover = do
  kept <- readIORef leftover
  writeIORef leftover BS.empty
  chunk <- if BS.null kept then refill else pure kept
  when (BS.null chunk) $ throwIO Closed
  pure chunk

-- A payload and the line break after it.
receiveExactly :: Connection -> Int -> IO ByteString
receiveExactly connection size = BS.concat <$> payloadChunks connection size (:) []

discard :: Connection -> Int -> IO ()
discard connection size = payloadChunks connection size (const id) ()

payloadChunks :: Connection -> Int -> (ByteString -> a -> a) -> a -> IO a
payloadChunks connection size keep end = go size <* lineBreak
  where
    next = nextChunk (recvData connection.context) connection.leftover
    takeUpTo n = do
      (part, rest) <- BS.splitAt n <$> next
      writeIORef connection.leftover rest
      pure part
    go 0 = pure end
    go n = do
      part <- takeUpTo n
      keep part <$> go (n - BS.length part)
    lineBreak = do
      first <- takeUpTo 2
      second <- if BS.length first < 2 then takeUpTo 1 else pure BS.empty
      unless (first <> second == "\r\n") $ throwIO Protocol
