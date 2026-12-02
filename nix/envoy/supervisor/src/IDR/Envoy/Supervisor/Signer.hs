{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE TypeFamilies #-}
{-# OPTIONS_GHC -Wno-orphans #-}

-- Certificates for the names that Envoy learns only as clients ask for them:
-- an on-demand certificate selector asks for one by the server name of a TLS
-- handshake, over delta SDS. The supervisor answers on a Unix socket in
-- Envoy's runtime directory, which only Envoy's user enters, with a
-- certificate that the intermediate CA of signer.json signs. Root issues that
-- intermediate each day; the CA above it stays sealed in root's state.
--
-- Envoy keeps a certificate until it is told to drop it: each client drops
-- its own oldest names beyond its share. It refuses a name that no host can
-- have by dropping it at once, which fails the handshake that asked for it.
-- Without signer.json, it refuses every name.
module IDR.Envoy.Supervisor.Signer (serve, stageSettings) where

import Control.Concurrent (MVar, newMVar, threadDelay, withMVar)
import Control.Concurrent.Async (mapConcurrently, race_, withAsync)
import Control.Concurrent.STM
import Control.Exception (bracket, bracket_, finally, throwIO)
import Control.Monad (forM_, forever, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), eitherDecodeStrict', encode, object, withObject, (.!=), (.:), (.:?), (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Foldable (toList)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing, listToMaybe)
import Data.ProtoLens (encodeMessage)
import Data.ProtoLens.Labels ()
import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, addUTCTime, defaultTimeLocale, formatTime, getCurrentTime, parseTimeM)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (filterBytes)
import IDR.Envoy.Supervisor.Runtime (Runtime (..), decodeFile, put)
import Network.GRPC.Common
import Network.GRPC.Common.Protobuf
import Network.GRPC.Server
import Network.GRPC.Server.Protobuf (ProtobufMethodsOf)
import Network.GRPC.Server.Run
import Network.GRPC.Server.StreamType
import Numeric (showHex)
import Proto.API.Sds qualified as P
import System.Directory (createDirectoryIfMissing, doesFileExist, listDirectory, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)

-- signer.json, which a generation that issues certificates on demand has.
data Settings = Settings {intermediate :: FilePath, maxNames :: Int, clients :: Set Text}
  deriving (Eq)

instance FromJSON Settings where
  parseJSON = withObject "signer.json" $ \o ->
    Settings <$> o .: "intermediate" <*> o .: "maxNames" <*> (Set.fromList <$> (o .:? "clients" .!= []))

readSettings :: FilePath -> IO (Maybe Settings)
readSettings path = traverse (either (fail . ((path ++ ": ") ++)) pure . eitherDecodeStrict') =<< readOptionalFile path

-- Admit clients from both generations while the listeners are being replaced.
stageSettings :: Runtime -> FilePath -> IO ()
stageSettings (Runtime root) directory = do
  let source = directory </> "signer.json"
      target = root </> "signer.json"
      names settings
        | Set.null (clients settings) = Set.singleton ""
        | otherwise = clients settings
  present <- doesFileExist source
  when present $ do
    settings <- decodeFile source
    earlier <- readOptionalFile target
    let previous = earlier >>= either (const Nothing) Just . eitherDecodeStrict'
        admitted = names settings <> maybe Set.empty names previous
        most = maximum [maxNames settings, maybe 0 maxNames previous, Set.size admitted]
    put (BL.toStrict (encode (object ["intermediate" .= intermediate settings, "maxNames" .= most, "clients" .= admitted]))) target

-- Older generations have a single shared namespace and no client header.
nameLimit :: Settings -> Text -> Maybe Int
nameLimit settings client
  | Set.null (clients settings) && T.null client = Just (maxNames settings)
  | Set.member client (clients settings) = Just (max 1 (maxNames settings `div` Set.size (clients settings)))
  | otherwise = Nothing

-- One version of the intermediate's file, with what signing needs: a private
-- copy of the file, the certificates after the one signed, the key of every
-- certificate signed with this version, a request for that key, and the
-- intermediate's end, which no certificate outlives.
data Authority = Authority
  { number :: Int,
    copy :: FilePath,
    chain :: Text,
    leafKey :: Text,
    request :: FilePath,
    ending :: UTCTime
  }

-- A name's secret, as Envoy receives it, and its version.
data Signed = Signed {version :: Text, secret :: P.Secret}

-- Cached certificates by name and insertion order for one mesh client.
data Cache = Cache (Map Text Signed) (Seq Text)

cacheName :: Int -> Text -> Signed -> Cache -> Cache
cacheName most name found cache@(Cache certificates order)
  | Map.member name certificates = cache
  | otherwise = trimCache most (Cache (Map.insert name found certificates) (order Seq.|> name))

trimCache :: Int -> Cache -> Cache
trimCache most (Cache certificates order) =
  let (old, keep) = Seq.splitAt (max 0 (Seq.length order - most)) order
   in Cache (foldr Map.delete certificates old) keep

data Shared = Shared
  { work :: FilePath,
    refreshLock :: MVar (),
    -- The settings and their authority; none refuses every name.
    current :: TVar (Maybe (Settings, Authority)),
    loadedIntermediate :: TVar (Maybe ByteString),
    -- The periodic refresh retries failed preparations. Handshakes only
    -- retry immediately when the intermediate changes.
    failed :: TVar (Maybe ByteString),
    versions :: TVar Int,
    signed :: TVar (Map Text Cache),
    -- Waiting work is served in client order and bounded by each share.
    signing :: TVar Int,
    pending :: TVar (Map Text Int),
    queue :: TVar (Seq (Text, TVar ())),
    -- Envoy opens a stream for each name. The names each client holds, by
    -- stream, oldest first, and the names that a stream is to drop.
    streams :: TVar Int,
    held :: TVar (Map Text (Seq (Int, Text))),
    evicted :: TVar (Map Int [Text])
  }

type DeltaSecrets = Protobuf P.SecretDiscoveryService "deltaSecrets"

newtype Client = Client Text deriving (Show)

instance ParseMetadata Client where
  parseMetadata headers =
    pure (Client (fromMaybe "" (listToMaybe [TE.decodeLatin1 value | CustomMetadata "idr-proxy-client" value <- headers])))

type instance RequestMetadata (Protobuf P.SecretDiscoveryService method) = Client

type instance ResponseInitialMetadata (Protobuf P.SecretDiscoveryService method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf P.SecretDiscoveryService method) = NoMetadata

secretType :: Text
secretType = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret"

serve :: Runtime -> IO ()
serve (Runtime root) = do
  shared <-
    Shared (root </> "signer")
      <$> newMVar ()
      <*> newTVarIO Nothing
      <*> newTVarIO Nothing
      <*> newTVarIO Nothing
      <*> newTVarIO 1
      <*> newTVarIO Map.empty
      <*> newTVarIO 0
      <*> newTVarIO Map.empty
      <*> newTVarIO Seq.empty
      <*> newTVarIO 0
      <*> newTVarIO Map.empty
      <*> newTVarIO Map.empty
  let socket = root </> "certificates.sock"
      methods :: Methods IO (ProtobufMethodsOf P.SecretDiscoveryService)
      methods = RawMethod (mkRpcHandler (answer root shared)) NoMoreMethods
      -- Envoy, the only peer, ends a stream for each name it drops: more
      -- than HTTP/2's default limit of resets a second.
      settings' = def {http2OverrideRstRateLimit = Just maxBound}
  withAsync (forever (refresh root shared Nothing >> threadDelay 10000000)) $ \_ ->
    forever $ do
      removeIfExists socket
      result <- trySync $ do
        server <- mkGrpcServer def (fromMethods methods)
        runServer settings' (ServerConfig {serverInsecure = Just (InsecureUnix socket), serverSecure = Nothing}) server
      either (logLine . ("The certificate signer stopped: " ++) . describe) pure result
      threadDelay 1000000

-- Reads signer.json and the intermediate again, and takes a new authority
-- once they changed. A version that cannot sign is not taken.
refresh :: FilePath -> Shared -> Maybe Text -> IO ()
refresh root shared requester = withMVar (refreshLock shared) $ \_ -> do
  existing <- readTVarIO (current shared)
  let alreadyAdmitted = do
        client <- requester
        (settings, _) <- existing
        nameLimit settings client
  when (isNothing alreadyAdmitted) $ do
    result <- trySync readAuthority
    either (logLine . ("The certificate signer cannot read its intermediate CA: " ++) . describe) pure result
  where
    readAuthority = do
      settings <- readSettings (root </> "signer.json")
      case settings of
        Nothing -> retire
        Just parsed -> do
          previous <- readTVarIO (current shared)
          file <- readOptionalFile (intermediate parsed)
          case file of
            Nothing -> keepAuthority parsed previous
            Just contents -> do
              loaded <- readTVarIO (loadedIntermediate shared)
              lastFailed <- readTVarIO (failed shared)
              if loaded == Just contents || (not (isNothing requester) && lastFailed == Just contents)
                then keepAuthority parsed previous
                else do
                  next <- readTVarIO (versions shared)
                  atomically (writeTVar (failed shared) (Just contents))
                  result <- trySync (prepare shared next contents)
                  case result of
                    Left failure -> keepAuthority parsed previous >> throwIO failure
                    Right authority -> do
                      atomically $ do
                        writeTVar (loadedIntermediate shared) (Just contents)
                        writeTVar (failed shared) Nothing
                        writeTVar (versions shared) (next + 1)
                        writeTVar (signed shared) Map.empty
                        publish parsed authority
                      -- Signing with the one before may still go on.
                      let active = show next : [show (number old) | Just (_, old) <- [previous]]
                      kept <- filter (`notElem` active) <$> listDirectory (work shared)
                      forM_ kept (removePathForcibly . (work shared </>))
    retire = atomically $ do
      writeTVar (loadedIntermediate shared) Nothing
      writeTVar (current shared) Nothing
      writeTVar (signed shared) Map.empty
    keepAuthority settings previous = forM_ previous $ \(had, authority) ->
      unless (settings == had) (atomically (publish settings authority))
    publish settings authority = do
      writeTVar (current shared) (Just (settings, authority))
      modifyTVar' (signed shared) (Map.mapMaybeWithKey (\client cache -> (\most -> trimCache (4 * most) cache) <$> nameLimit settings client))
      grouped <- readTVar (held shared)
      forM_ (Map.toList grouped) $ \(client, names) -> do
        let most = fromMaybe 0 (nameLimit settings client)
            (oldest, keep) = Seq.splitAt (max 0 (Seq.length names - most)) names
        updateHeld shared client (const keep)
        forM_ oldest $ \(stream, name) ->
          modifyTVar' (evicted shared) (Map.insertWith (flip (++)) stream [name])

openssl :: [String] -> ByteString -> IO ByteString
openssl args input = do
  (status, output, errors) <- filterBytes "openssl" args input
  case status of
    ExitSuccess -> pure output
    ExitFailure _ -> fail ("openssl " ++ unwords (take 2 args) ++ ": " ++ BC.unpack (BC.strip errors))

-- The PEM blocks of a kind, each with its lines.
blocks :: Text -> Text -> [Text]
blocks kind contents = go (T.lines contents)
  where
    begin = "-----BEGIN " <> kind <> "-----"
    end = "-----END " <> kind <> "-----"
    go ls = case dropWhile ((/= begin) . T.strip) ls of
      [] -> []
      _ : rest ->
        let (inner, after) = break ((== end) . T.strip) rest
         in T.unlines ([begin] ++ map T.strip inner ++ [end]) : go (drop 1 after)

prepare :: Shared -> Int -> ByteString -> IO Authority
prepare shared n contents = do
  let directory = work shared </> show n
      text = TE.decodeUtf8 contents
  createDirectoryIfMissing True (work shared)
  setFileMode (work shared) 0o700
  removePathForcibly directory
  createDirectoryIfMissing True directory
  setFileMode directory 0o700
  let storeFile name bytes = privateFile (directory </> name) >>= \f -> write Atomic (Just 0o600) f bytes
  storeFile "intermediate.pem" contents
  key <- openssl ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"] ""
  storeFile "leaf.key" key
  asked <- openssl ["req", "-new", "-key", "/dev/stdin", "-subj", "/O=idr forward proxy"] key
  storeFile "leaf.csr" asked
  end <- openssl ["x509", "-noout", "-enddate", "-in", directory </> "intermediate.pem"] ""
  ending' <- case T.stripPrefix "notAfter=" (T.strip (TE.decodeUtf8 end)) of
    Just date | Just time <- parseTimeM True defaultTimeLocale "%b %e %H:%M:%S %Y GMT" (T.unpack date) -> pure time
    _ -> fail "the intermediate CA has no end that openssl tells"
  time <- getCurrentTime
  when (ending' <= time) (fail "the intermediate CA has expired")
  case blocks "CERTIFICATE" text of
    [] -> fail "the intermediate CA's file has no certificate"
    certificates ->
      pure
        Authority
          { number = n,
            copy = directory </> "intermediate.pem",
            chain = T.concat certificates,
            leafKey = TE.decodeUtf8 key,
            request = directory </> "leaf.csr",
            ending = ending'
          }

-- A name that a host can have: labels of letters, digits and hyphens, not
-- all digits at the end, as an address would be.
hostName :: Text -> Bool
hostName name =
  T.length name <= 253 && not (null labels) && all label labels && not (T.all isDigit (last labels))
  where
    labels = T.splitOn "." name
    label l =
      not (T.null l)
        && T.length l <= 63
        && T.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c == '-') l
        && T.head l /= '-'
        && T.last l /= '-'

utc :: UTCTime -> String
utc = formatTime defaultTimeLocale "%Y%m%d%H%M%SZ"

sign :: Authority -> Text -> IO Signed
sign authority name = do
  random <- getRandomBytes 16 :: IO ByteString
  start <- addUTCTime (-3600) <$> getCurrentTime
  let serial = "0x" ++ concatMap (\b -> (if b < 16 then ('0' :) else id) (showHex b "")) (BS.unpack random)
      extensions =
        BC.unlines
          [ "basicConstraints=critical,CA:FALSE",
            "keyUsage=critical,digitalSignature",
            "extendedKeyUsage=serverAuth",
            "subjectAltName=DNS:" <> TE.encodeUtf8 (T.toLower name),
            "authorityKeyIdentifier=keyid"
          ]
  leaf <-
    openssl
      ["x509", "-req", "-in", request authority, "-CA", copy authority, "-CAkey", copy authority, "-set_serial", serial, "-not_before", utc start, "-not_after", utc (ending authority), "-extfile", "/dev/stdin"]
      extensions
  let certificates = T.strip (TE.decodeUtf8 leaf) <> "\n" <> chain authority
      source text = defMessage & #inlineString .~ text
      secret' =
        defMessage
          & #name .~ name
          & #tlsCertificate .~ (defMessage & #certificateChain .~ source certificates & #privateKey .~ source (leafKey authority))
  pure (Signed (T.pack (take 16 (show (hash (TE.encodeUtf8 certificates) :: Digest SHA256)))) secret')

-- Bound work before it can wait for OpenSSL. A client that gets a slot
-- moves behind the other clients that already have work waiting.
withSigningSlot :: Shared -> Text -> Int -> IO a -> IO (Maybe a)
withSigningSlot shared client expected action = do
  ticket <- newTVarIO ()
  bracket (atomically (reserve ticket)) (\admitted -> when admitted (atomically (release ticket))) $ \admitted ->
    if admitted
      then Just <$> bracket_ (atomically (takeSlot ticket)) (atomically releaseSlot) action
      else pure Nothing
  where
    slots = 4
    reserve ticket = do
      configured <- readTVar (current shared)
      outstanding <- readTVar (pending shared)
      case configured of
        Just (settings, authority)
          | number authority == expected,
            Just most <- nameLimit settings client,
            Map.findWithDefault 0 client outstanding < max (2 * slots) most,
            sum outstanding < maxNames settings -> do
              writeTVar (pending shared) (Map.insertWith (+) client 1 outstanding)
              modifyTVar' (queue shared) (Seq.|> (client, ticket))
              pure True
        _ -> pure False
    release ticket = do
      modifyTVar' (queue shared) (Seq.filter ((/= ticket) . snd))
      modifyTVar' (pending shared) (Map.update (\n -> if n == 1 then Nothing else Just (n - 1)) client)
    takeSlot ticket = do
      active <- readTVar (signing shared)
      check (active < slots)
      waiting <- readTVar (queue shared)
      case Seq.viewl waiting of
        (_, first) Seq.:< rest | first == ticket -> do
          let (same, others) = Seq.partition ((== client) . fst) rest
          writeTVar (queue shared) (others <> same)
          writeTVar (signing shared) (active + 1)
        _ -> retry
    releaseSlot = modifyTVar' (signing shared) (subtract 1)

-- The name's secret with the current authority, or none for a name that it
-- refuses.
certificate :: Shared -> Text -> Text -> IO (Maybe Signed)
certificate shared client name = do
  time <- getCurrentTime
  (now, cache) <- atomically $ (,) <$> readTVar (current shared) <*> readTVar (signed shared)
  case now of
    Just (settings, authority)
      | hostName name,
        time < ending authority,
        Just _ <- nameLimit settings client -> do
          let known = do
                Cache certificates _ <- Map.lookup client cache
                Map.lookup name certificates
          case known of
            Just found -> pure (Just found)
            Nothing -> do
              result <- withSigningSlot shared client (number authority) (trySync (sign authority name))
              fresh <- atomically $ do
                latest <- readTVar (current shared)
                case latest of
                  Just (currentSettings, currentAuthority)
                    | number currentAuthority == number authority,
                      Just most <- nameLimit currentSettings client -> do
                        forM_ result $ \outcome -> forM_ outcome $ \made ->
                          modifyTVar' (signed shared) $
                            Map.alter (Just . cacheName (4 * most) name made . fromMaybe (Cache Map.empty Seq.empty)) client
                        pure True
                  _ -> pure False
              if fresh
                then case result of
                  Just (Left failure) -> Nothing <$ logLine ("Could not sign a certificate for " ++ T.unpack name ++ ": " ++ describe failure)
                  Just (Right made) -> pure (Just made)
                  Nothing -> pure Nothing
                else certificate shared client name
    _ -> pure Nothing

-- The authority's number, which changes once it renews.
authorityNumber :: Shared -> STM (Maybe Int)
authorityNumber shared = fmap (number . snd) <$> readTVar (current shared)

updateHeld :: Shared -> Text -> (Seq (Int, Text) -> Seq (Int, Text)) -> STM ()
updateHeld shared client update = modifyTVar' (held shared) $ Map.alter (keep . update . fromMaybe Seq.empty) client
  where
    keep names = if Seq.null names then Nothing else Just names

-- What a stream waits for: a request of Envoy's, or its end; names that the
-- stream is to drop; or a new authority.
data Event
  = Asked (Maybe P.DeltaDiscoveryRequest)
  | Evicted [Text]
  | Renewed (Maybe Int)

-- One stream of Envoy's, with the names it holds. Envoy opens one for each
-- name, so the client's limit applies across its streams: beyond it, the
-- oldest go, whichever stream holds them.
answer :: FilePath -> Shared -> Call DeltaSecrets -> IO ()
answer root shared call = do
  Client client <- getRequestMetadata call
  knownClient <- readTVarIO (current shared)
  -- The new LDS can start asking before the periodic refresh has run.
  when (isNothing (knownClient >>= \(settings, _) -> nameLimit settings client)) (refresh root shared (Just client))
  me <- atomically (stateTVar (streams shared) (\n -> (n, n + 1)))
  requests <- newTQueueIO
  aborted <- newEmptyTMVarIO
  let receive = do
        element <- recvInput call
        case element of
          StreamElem r -> atomically (writeTQueue requests (Just (getProto r))) >> receive
          FinalElem r _ -> atomically (writeTQueue requests (Just (getProto r)))
          NoMoreElems _ -> pure ()
      -- A graceful half-close still permits replies to pending requests.
      -- A transport failure cancels queued or running signing work.
      received = do
        ended <- trySync receive
        atomically $ case ended of
          Right () -> writeTQueue requests Nothing
          Left _ -> putTMVar aborted ()
      -- However the stream ends, its names are no longer held.
      release = atomically $ do
        updateHeld shared client (Seq.filter ((/= me) . fst))
        modifyTVar' (evicted shared) (Map.delete me)
  ( withAsync received $ \_ -> do
      start <- atomically (authorityNumber shared)
      race_ (atomically (readTMVar aborted)) (loop client me requests start [] (0 :: Int))
    )
    `finally` release
  where
    loop client me requests known names nonce = do
      next <-
        atomically $
          (Asked <$> readTQueue requests)
            `orElse` ( do
                         dropping <- Map.findWithDefault [] me <$> readTVar (evicted shared)
                         when (null dropping) retry
                         Evicted dropping <$ modifyTVar' (evicted shared) (Map.delete me)
                     )
            `orElse` (authorityNumber shared >>= \n -> if n /= known then pure (Renewed n) else retry)
      case next of
        Asked Nothing -> () <$ trySync (sendTrailers call NoMetadata)
        Asked (Just request') -> do
          let failure = request' ^. #errorDetail
          when (failure ^. #code /= 0) $
            logLine ("Envoy refused a certificate of the signer: " ++ T.unpack (failure ^. #message))
          let dropped = request' ^. #resourceNamesUnsubscribe
              kept = filter (`notElem` dropped) names
              asked = nub (request' ^. #resourceNamesSubscribe ++ Map.keys (request' ^. #initialResourceVersions))
              new = filter (`notElem` kept) asked
          unless (null dropped) . atomically $
            updateHeld shared client (Seq.filter (\(stream, name) -> stream /= me || name `notElem` dropped))
          if null new
            then loop client me requests known kept nonce
            else respond client me requests known kept new nonce
        Evicted dropping -> do
          let gone = filter (`elem` names) dropping
          send [] gone nonce
          loop client me requests known (filter (`notElem` gone) names) (nonce + 1)
        -- Let future handshakes fetch names as needed with the new authority.
        -- Established connections keep using the certificate they negotiated.
        Renewed n -> do
          atomically $ updateHeld shared client (Seq.filter ((/= me) . fst))
          send [] names nonce
          loop client me requests n [] (nonce + 1)

    respond client me requests known kept new nonce = do
      results <- mapConcurrently (\name -> (name,) <$> certificate shared client name) new
      let served = [name | (name, Just _) <- results]
          refused = [name | (name, Nothing) <- results]
      -- The names beyond the limit that this stream holds itself.
      own <- atomically $ do
        current' <- readTVar (current shared)
        grouped <- readTVar (held shared)
        let most = fromMaybe 0 (current' >>= \(settings, _) -> nameLimit settings client)
            everything = Map.findWithDefault Seq.empty client grouped <> Seq.fromList (map (me,) served)
            (oldest, rest) = Seq.splitAt (max 0 (Seq.length everything - most)) everything
        updateHeld shared client (const rest)
        forM_ [entry | entry@(stream, _) <- toList oldest, stream /= me] $ \(stream, name) ->
          modifyTVar' (evicted shared) (Map.insertWith (flip (++)) stream [name])
        pure [name | (stream, name) <- toList oldest, stream == me]
      let resources = [resource name found | (name, Just found) <- results, name `notElem` own]
      send resources (refused ++ own) nonce
      loop client me requests known (filter (`notElem` own) (kept ++ served)) (nonce + 1)

    send resources removed nonce =
      unless (null resources && null removed) $
        sendNextOutput call . Proto $
          defMessage
            & #typeUrl .~ secretType
            & #nonce .~ T.pack (show nonce)
            & #resources .~ resources
            & #removedResources .~ removed

    resource name found =
      defMessage
        & #name .~ name
        & #version .~ version found
        & #resource .~ (defMessage & #typeUrl .~ secretType & #value .~ encodeMessage (secret found))
