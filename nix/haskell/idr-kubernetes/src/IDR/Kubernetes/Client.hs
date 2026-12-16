{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- A Kubernetes API client with a client certificate: single requests, and
-- complete lists that watches keep current.
module IDR.Kubernetes.Client
  ( Endpoint (..),
    Client,
    newClient,
    onUnauthorized,
    Body (..),
    Failure (..),
    request,
    exchange,
    list,
    Change (..),
    follow,
    field,
    at,
    text,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Exception (Exception (..), IOException, catch, throwIO)
import Control.Monad (when)
import Data.Aeson (FromJSON, ToJSON, Value (..), decodeStrict', eitherDecodeStrict', encode)
import Data.Aeson.Key (Key)
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as BC
import Data.Default (def)
import Data.Foldable (toList)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.IP (fromIPv4, fromIPv6b)
import Data.Maybe (fromMaybe, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Data.X509 (AltName (AltNameDNS, AltNameIP), ExtKeyUsagePurpose (KeyUsagePurpose_ServerAuth), ExtSubjectAltName (ExtSubjectAltName), HashALG (HashSHA256), certExtensions, extensionGet)
import Data.X509.CertificateStore (readCertificateStore)
import Data.X509.Validation (FailedReason (NameMismatch), checkLeafKeyPurpose, defaultChecks, defaultHooks, hookValidateName, validate)
import GHC.Generics (Generic)
import IDR.Common.Log (describe, logLine, trySync)
import Network.Connection (ConnectionParams (ConnectionParams), TLSSettings (TLSSettings), connectFromSocket, connectionClose, connectionGetChunk, connectionPut, initConnectionContext)
import Network.HTTP.Client qualified as H
import Network.HTTP.Client.Internal (makeConnection, strippedHostName, withSocket)
import Network.HTTP.Client.TLS (mkManagerSettings)
import Network.HTTP.Types (Method, hContentType, methodGet, renderSimpleQuery, statusCode)
import Network.TLS qualified as TLS
import Network.TLS.Extra.Cipher (ciphersuite_default)
import System.Directory (getModificationTime)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Endpoint = Endpoint
  { -- | https://host:port
    server :: Text,
    -- | Name to ask for and to verify, when it differs from the URL's host.
    tlsServerName :: Maybe Text,
    caFile :: FilePath,
    certFile :: FilePath,
    keyFile :: FilePath
  }
  deriving (Generic, FromJSON, ToJSON)

-- Connections belong to the version of the certificate file that opened them.
-- Reads and writes have separate ones: http-client sends a request again when
-- a connection that it reused fails before the answer, and a write may have
-- taken effect by then.
data Client = Client Endpoint H.Request H.ManagerSettings (IORef (Maybe (UTCTime, (H.Manager, H.Manager))))

newClient :: Endpoint -> IO Client
newClient e = do
  base <- H.parseRequest (T.unpack e.server)
  when (not (H.secure base)) (fail "The Kubernetes API needs an HTTPS endpoint")
  store <- readCertificateStore e.caFile >>= maybe (fail "Cannot read the Kubernetes CA bundle") pure
  context <- initConnectionContext
  let name = maybe (strippedHostName (BC.unpack (H.host base))) T.unpack e.tlsServerName
      params = TLS.defaultParamsClient name ""
      -- Each new connection reads the certificate, which may be renewed.
      credential _ = Just <$> (TLS.credentialLoadX509 e.certFile e.keyFile >>= either fail pure)
      tls =
        params
          { TLS.clientShared = (TLS.clientShared params) {TLS.sharedCAStore = store},
            TLS.clientHooks = (TLS.clientHooks params) {TLS.onCertificateRequest = credential, TLS.onServerCertificate = certified},
            -- SNI has no form for an address (RFC 6066).
            TLS.clientUseServerNameIndication = isNothing (literal name),
            TLS.clientSupported = def {TLS.supportedCiphers = ciphersuite_default}
          }
      -- crypton-connection asks for and verifies the host that it is given,
      -- whatever the parameters say. It gets the certificate's name with a
      -- socket to the URL's host, which each new connection resolves again.
      secure address host port = withSocket (const (pure ())) address host port $ \socket -> do
        connection <- connectFromSocket context socket (ConnectionParams name (fromIntegral port) (Just (TLSSettings tls)) Nothing)
        makeConnection
          (connectionGetChunk connection)
          (connectionPut connection)
          -- The socket may be gone already.
          (connectionClose connection `catch` \(_ :: IOException) -> pure ())
      settings = (mkManagerSettings (TLSSettings tls) Nothing) {H.managerTlsConnection = pure secure}
  Client e base {H.responseTimeout = H.responseTimeoutMicro 15_000_000, H.redirectCount = 0} (H.managerSetProxy H.noProxy settings) <$> newIORef Nothing

-- | Notify the certificate provider on a 401, including on watches.
-- Leave the response and any decision to retry to the caller.
onUnauthorized :: IO () -> Client -> Client
onUnauthorized notify (Client e base settings current) =
  Client e base {H.checkResponse = check} settings current
  where
    check req response = do
      when (statusCode (H.responseStatus response) == 401) notify
      H.checkResponse base req response

-- The address that a name is, in the bytes of a certificate.
literal :: String -> Maybe B.ByteString
literal name = B.pack . map fromIntegral <$> ((fromIPv4 <$> readMaybe name) <|> (fromIPv6b <$> readMaybe name))

-- The library's validation, for a certificate that may serve. Until
-- crypton-x509-validation 1.10.2 it takes the common name for an address, or
-- for a host, when the alternative names include none for DNS.
certified :: TLS.OnServerCertificate
certified = validate HashSHA256 defaultHooks {hookValidateName = named} defaultChecks {checkLeafKeyPurpose = [KeyUsagePurpose_ServerAuth]}
  where
    named name certificate = case (literal name, extensionGet (certExtensions certificate)) of
      (Just address, Just (ExtSubjectAltName names)) | AltNameIP address `elem` names -> []
      (Nothing, Just (ExtSubjectAltName names)) | null [() | AltNameDNS _ <- names] -> [NameMismatch name]
      (Nothing, _) -> hookValidateName defaultHooks name certificate
      _ -> [NameMismatch name]

-- The API server identifies a client once per connection. A renewed
-- certificate therefore gets new ones, and idle ones of the old are dropped.
connections :: Client -> Method -> IO H.Manager
connections (Client e _ settings current) verb = do
  version <- getModificationTime e.certFile
  known <- readIORef current
  (reading, writing) <- case known of
    Just (since, managers) | since == version -> pure managers
    _ -> do
      -- A write is never sent twice, so it gets a fresh connection: one that
      -- the server closed while idle in the pool would fail it.
      managers <- (,) <$> H.newManager settings <*> H.newManager settings {H.managerRetryableException = const False, H.managerIdleConnectionCount = 0}
      writeIORef current (Just (version, managers))
      pure managers
  pure (if verb == methodGet then reading else writing)

data Body
  = None
  | JSON Value
  | MergePatch Value
  | -- | Merges lists such as the conditions of a Pod by their key.
    StrategicPatch Value
  | -- | Server-side apply, in JSON, which is YAML too.
    ApplyPatch Value
  | -- | RFC 6902 operations, such as tests of the UID and resourceVersion.
    JSONPatch Value

-- | An answer that says nothing reliable about the object.
newtype Failure = Failure String deriving (Show)

instance Exception Failure where
  displayException (Failure s) = s

prepare :: Client -> Method -> Text -> [(Text, Text)] -> Body -> H.Request
prepare (Client _ base _ _) verb path query body =
  case body of
    None -> plain
    JSON v -> with "application/json" v
    MergePatch v -> with "application/merge-patch+json" v
    StrategicPatch v -> with "application/strategic-merge-patch+json" v
    ApplyPatch v -> with "application/apply-patch+yaml" v
    JSONPatch v -> with "application/json-patch+json" v
  where
    plain = base {H.method = verb, H.path = TE.encodeUtf8 path, H.queryString = renderSimpleQuery True [(TE.encodeUtf8 k, TE.encodeUtf8 v) | (k, v) <- query]}
    with kind v = plain {H.requestHeaders = [(hContentType, kind)], H.requestBody = H.RequestBodyLBS (encode v)}

-- | One request, as the status code and the object or Status in the answer.
-- Refusals that a later attempt may overcome, 401 and 429, are failures.
request :: Client -> Method -> Text -> [(Text, Text)] -> Body -> IO (Int, Value)
request client verb path query body = do
  (code, v) <- exchange client verb path query body
  when (code `elem` [401, 429]) (throwIO (Failure (T.unpack path ++ ": HTTP " ++ show code)))
  pure (code, v)

-- | One request, as the status code and the object or Status in any answer
-- below 500, such as the 429 of an eviction that a disruption budget forbids.
exchange :: Client -> Method -> Text -> [(Text, Text)] -> Body -> IO (Int, Value)
exchange client@(Client _ _ _ current) verb path query body = do
  manager <- connections client verb
  answer <- timeout 30_000_000 . H.withResponse (prepare client verb path query body) manager $ \response ->
    (,) (statusCode (H.responseStatus response)) . B.concat <$> H.brConsume (H.responseBody response)
  (code, raw) <- maybe (throwIO (Failure (T.unpack path ++ ": timed out"))) pure answer
  -- The server no longer accepts the certificate of these connections. New
  -- ones read the certificate file again.
  when (code == 401) (writeIORef current Nothing)
  when (code >= 500) (throwIO (Failure (T.unpack path ++ ": HTTP " ++ show code)))
  pure (code, fromMaybe Null (decodeStrict' raw))

-- | All objects of one version of the collection, across its pages.
list :: Client -> Text -> [(Text, Text)] -> IO (Text, [Value])
list client path query = go [] ""
  where
    go pages token = do
      (code, page) <- request client "GET" path (("limit", "500") : [("continue", token) | token /= ""] ++ query) None
      when (code /= 200) (throwIO (Failure (T.unpack path ++ ": HTTP " ++ show code ++ " " ++ T.unpack (text page ["message"]))))
      items <- case field page "items" of
        Array xs -> pure (toList xs)
        Null -> pure []
        _ -> throwIO (Failure (T.unpack path ++ ": not a list"))
      case text page ["metadata", "continue"] of
        "" -> pure (text page ["metadata", "resourceVersion"], concat (reverse (items : pages)))
        next -> go (items : pages) next

data Change
  = -- | The complete collection, which replaces everything known before.
    Listed [Value]
  | Put Value
  | Gone Value
  | -- | The connection answered, without a change.
    Alive

-- | Reports a collection and then its changes for good. After an outage it
-- goes on where it stopped, or lists the collection again when the server
-- no longer has the changes in between.
follow :: Client -> Text -> [(Text, Text)] -> (Change -> IO ()) -> IO a
follow client path query emit = relist 1
  where
    relist :: Int -> IO a
    relist delay =
      trySync (list client path query) >>= \case
        Right (version, items) -> emit (Listed items) >> watch 1 version
        Left e -> pause "list" delay (describe e) >> relist (min 30 (delay * 2))
    pause what delay reason = do
      logLine ("Cannot " ++ what ++ " " ++ T.unpack path ++ ", retrying: " ++ reason)
      threadDelay (delay * 1_000_000)
    watch delay version = do
      -- The version that the last reported event had. A connection that breaks
      -- must not bring back what it already replaced.
      reached <- newIORef version
      let options = [("watch", "true"), ("allowWatchBookmarks", "true"), ("timeoutSeconds", "290"), ("resourceVersion", version)]
      outcome <- trySync $ do
        manager <- connections client methodGet
        H.withResponse (prepare client "GET" path (options ++ query) None) manager (events reached)
      case outcome of
        Right (Just next) -> watch 1 next
        Right Nothing -> relist 1
        Left e -> do
          pause "watch" delay (describe e)
          next <- readIORef reached
          watch (if next == version then min 30 (delay * 2) else 1) next
    events reached response
      | code == 410 = pure Nothing
      | code /= 200 = throwIO (Failure ("HTTP " ++ show code))
      | otherwise = consume ""
      where
        code = statusCode (H.responseStatus response)
        consume rest = do
          -- The server sends a bookmark about once a minute. Silence means
          -- that the connection is lost.
          chunk <- timeout 150_000_000 (H.brRead (H.responseBody response)) >>= maybe (throwIO (Failure "no answer")) pure
          if B.null chunk
            then Just <$> readIORef reached
            else do
              let whole = BC.split '\n' (rest <> chunk)
              deliver (init whole) >>= \current -> if current then consume (last whole) else pure Nothing
        deliver [] = pure True
        deliver (line : more)
          | B.null line = deliver more
          | otherwise = do
              event <- either (throwIO . Failure) pure (eitherDecodeStrict' line)
              let object = field event "object"
                  next = text object ["metadata", "resourceVersion"]
                  report change = emit change >> writeIORef reached next >> deliver more
              case text event ["type"] of
                "ERROR" | field object "code" == Number 410 -> pure False
                "ERROR" -> throwIO (Failure (T.unpack (text object ["message"])))
                "BOOKMARK" -> report Alive
                "DELETED" -> report (Gone object)
                _ -> report (Put object)

field :: Value -> Key -> Value
field (Object o) k = fromMaybe Null (K.lookup k o)
field _ _ = Null

at :: Value -> [Key] -> Value
at = foldl field

-- | The text at a path, empty when it is missing.
text :: Value -> [Key] -> Text
text v ks = case at v ks of
  String s -> s
  _ -> ""
