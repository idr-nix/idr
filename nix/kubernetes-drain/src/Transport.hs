{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Transport (serve, request) where

import API (unanswered)
import Control.Concurrent (forkFinally, newQSem, signalQSem, waitQSem)
import Control.Exception (IOException, SomeException, bracket, catch, displayException, finally, fromException, handleJust, throwIO, try)
import Control.Monad (forM_, forever, unless, void, when, zipWithM_)
import Crypto.Error (CryptoFailable (..))
import Crypto.PubKey.Ed25519 qualified as Ed
import Data.Aeson (Value (String), toJSON)
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Default (def)
import Data.IORef
import Data.List (nub)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.X509.CertificateStore (readCertificateStore)
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (trySync)
import IDR.Common.Process (filterBytes)
import Metrics (count, observeSeconds)
import Network.Socket qualified as N
import Network.TLS
import Network.TLS.Extra.Cipher (ciphersuite_default)
import Protocol
import System.Exit (ExitCode (..))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (isUserError)

send :: Context -> B.ByteString -> IO ()
send c body = sendData c (BL.fromStrict (B.snoc body 10))

receive :: Context -> IO B.ByteString
receive c = loop ""
  where
    loop acc = do
      part <- recvData c
      let allBytes = acc <> part
      when (B.null part) (unanswered "Receiving" "drain message" "Connection closed")
      check (B.length allBytes <= 16384) "Invalid drain message"
      case B.break (== 10) allBytes of
        (body, "\n") -> pure body
        (_, extra) | B.null extra -> loop allBytes
        _ -> fail "Unexpected additional message"

said :: B.ByteString -> String
said = T.unpack . T.strip . T.decodeUtf8Lenient

request :: NE.NonEmpty Client -> Request -> IO Reply
request clients req = handleJust disconnected (unanswered "Connecting to" (T.pack (NE.head clients).host) . displayException) $ do
  let settings = NE.head clients
  store <- readCertificateStore settings.caFile >>= maybe (fail "Cannot read drain CA") pure
  let base = defaultParamsClient settings.host ""
      params = base {clientShared = (clientShared base) {sharedCAStore = store}, clientSupported = (clientSupported base) {supportedCiphers = ciphersuite_default}}
  addresses <- N.getAddrInfo (Just N.defaultHints {N.addrSocketType = N.Stream}) (Just settings.host) (Just (show settings.port))
  case addresses of
    [] -> fail "No address for the drain controller"
    addr : _ -> bracket (N.openSocket addr) N.close $ \sock -> do
      N.connect sock (N.addrAddress addr)
      c <- contextNew sock params
      handshake c
      send c (bytes req)
      challenge <- receive c
      (salt, echoed) <- decodeIO challenge
      check (echoed == req && T.length salt == 44 && challenge == bytes (salt, req)) "Wrong drain challenge"
      signatures <- mapM (sign challenge) clients
      send c (bytes signatures)
      receive c >>= decodeIO
  where
    -- A restart can also close the connection during the TLS handshake.
    disconnected err =
      let closed reason = if reason `elem` [Error_EOF, Error_TCP_Terminate] then Just err else Nothing
       in case err of
            HandshakeFailed reason -> closed reason
            PostHandshake reason -> closed reason
            Terminated _ _ reason -> closed reason
            Uncontextualized reason -> closed reason
            _ -> Nothing
    sign challenge client = case client.signDrain of
      signer : args -> do
        (code, signature, errors) <- filterBytes signer args challenge
        check (code == ExitSuccess) ("Worker proof failed: " ++ said errors)
        pure (T.strip (T.decodeUtf8 signature))
      [] -> fail "Missing worker proof command"

serve :: Server -> (Request -> IO Reply) -> IO ()
serve settings run = do
  credential <- credentialLoadX509 settings.cert settings.key >>= either fail pure
  let params = def {serverShared = def {sharedCredentials = Credentials [credential]}, serverSupported = def {supportedCiphers = ciphersuite_default}}
  permits <- newQSem 16
  accepted <- newIORef Map.empty
  bracket (N.socket N.AF_INET6 N.Stream N.defaultProtocol) N.close $ \listener -> do
    N.setSocketOption listener N.ReuseAddr 1
    N.setSocketOption listener N.IPv6Only 0
    N.bind listener (N.SockAddrInet6 (fromIntegral settings.port) 0 (0, 0, 0, 0) 0)
    N.listen listener 16
    forever $ do
      waitQSem permits
      (conn, _) <- N.accept listener
      void $ forkFinally (timed 120 (handle accepted conn params)) $ \res -> do
        N.close conn
        signalQSem permits
        either (hPutStrLn stderr . displayException) pure res
  where
    handle accepted sock params = do
      c <- contextNew sock (params :: ServerParams)
      req <- timed 15 $ do
        handshake c
        req <- receive c >>= decodeIO
        let group = NE.toList req.ticket.bindings
            unique f = length (nub (map f group)) == length group
        check (unique (.nodeName) && unique (.nodeUID) && unique (.publicKey) && all (\b -> b.version == 1 && validName b.nodeName && b.cluster == (NE.head req.ticket.bindings).cluster && all (not . T.null) [b.nodeUID, b.cluster, req.ticket.operation]) group) "Invalid binding"
        forM_ req.ticket.volumes $ \vs -> check (length group == 1 && all validName vs) "Invalid volumes to stage again"
        salt <- nonce
        let challenge = bytes (salt, req)
        send c challenge
        signatures <- receive c >>= decodeIO @[T.Text]
        check (length signatures == length group) "Missing worker proof"
        zipWithM_ (authenticate accepted challenge) group signatures `catch` \e -> do
          let reply
                | maybe False isUserError (fromException e) = Fault "The drain controller could not verify this worker. Its journal names the reason."
                | otherwise = unavailable req.action "The drain controller cannot read the registration of this worker. Its journal names the reason."
          _ <- trySync (send c (bytes reply))
          throwIO (e :: SomeException)
        pure req
      let action = case toJSON req.action of String name -> T.toLower name; _ -> ""
      start <- getMonotonicTime
      result <- try (run req) `finally` (getMonotonicTime >>= observeSeconds "idr_kubernetes_drain_worker_requests" [("action", action)] . subtract start)
      let failed e = (if isUserError e then Fault else unavailable req.action) (displayException @IOException e)
      send c (bytes (either failed id result))
      bye c
    authenticate accepted challenge b signature = do
      registered accepted b
      let decode64 = either fail pure . Base64.decode
      key <- decode64 (T.encodeUtf8 b.publicKey)
      sig <- decode64 (T.encodeUtf8 signature)
      case (Ed.publicKey key, Ed.signature sig) of
        (CryptoPassed pk, CryptoPassed proof) -> check (Ed.verify pk ("idr-kubernetes-drain-v1\0" <> challenge) proof) "Invalid worker signature"
        _ -> fail "Malformed worker proof"
    -- A worker asks about once a second during its turn, and each read of the
    -- registration starts a process. An accepted binding counts for 15 seconds,
    -- which bounds how long a retired one still does. Every action on a Node
    -- checks its UID itself.
    registered :: IORef (Map.Map T.Text (Double, Binding)) -> Binding -> IO ()
    registered accepted b = do
      now <- getMonotonicTime
      let recent = Map.filter ((> now - 15) . fst)
      known <- recent <$> readIORef accepted
      unless (fmap snd (Map.lookup b.nodeName known) == Just b) $ do
        count "idr_kubernetes_drain_binding_reads_total" [] 1
        trusted <- case settings.bindingCommand of
          cmd : args -> do
            (code, raw, errors) <- filterBytes cmd (args ++ [T.unpack b.nodeName]) ""
            unless (code == ExitSuccess) (unanswered "Reading the registration of worker" b.nodeName (said errors))
            decodeIO raw
          [] -> fail "Missing binding command"
        check (trusted == b) "Foreign worker or retired binding"
        atomicModifyIORef' accepted (\m -> (Map.insert b.nodeName (now, b) (recent m), ()))
