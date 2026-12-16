{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# OPTIONS_GHC -Wno-orphans #-}

module IDR.Mesh.Etcd.Connection
  ( Client,
    clusterId,
    checkCluster,
    Timeouts (..),
    connect,
    Connector,
    prepare,
    usage,
    clientMeter,
    open,
    withSameCluster,
    unary,
    unaryWith,
    stream,
    retryLeaseStream,
    permissionDenied,
    withWatchProbe,
    expiredWatchReason,
    withAddressRefresh,
    deadline,
    deadlineMicros,
  )
where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (Async, async, cancel, link, mapConcurrently_, wait, waitAnySTM, withAsync)
import Control.Concurrent.MVar
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTVarIO,
    orElse,
    readTVar,
    readTVarIO,
    registerDelay,
    writeTVar,
  )
import Control.Exception
  ( Exception (displayException),
    SomeAsyncException,
    SomeException,
    bracket,
    catch,
    fromException,
    mask,
    mask_,
    onException,
    throwIO,
    toException,
    try,
    tryJust,
  )
import Control.Monad (forM_, forever, guard, join, mfilter, unless, void, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B8
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IP (IP (IPv6))
import Data.List (delete, nub, partition)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Maybe (isJust, isNothing)
import Data.ProtoLens.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Unique (newUnique)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Common (readRegularFile)
import IDR.Mesh.Etcd.Config (Server (..))
import IDR.Mesh.Etcd.Types (ClusterId (..))
import IDR.Mesh.Etcd.Usage (Meter, Usage (..), count, newMeter, usageOf)
import IDR.Mesh.IP (numericHostIP, parseHost)
import IDR.Mesh.Port (parsePort)
import Network.GRPC.Client qualified as G
import Network.GRPC.Common
import Network.GRPC.Common.Exception (withoutAnnotations)
import Network.GRPC.Common.Protobuf
import Network.HTTP2.Client qualified as H2
import Network.TLS (TLSError (Error_EOF, Error_TCP_Terminate), TLSException (..))
import Network.URI (URI (..), URIAuth (..), parseURI, unEscapeString)
import Proto.API.Etcd qualified as P
import System.Exit (ExitCode (ExitSuccess))
import System.IO.Error (isPermissionError, isUserError, tryIOError)
import System.ThreadManager (KilledByThreadManager (..))
import System.Timeout (timeout)

-- etcd returns a bearer token from Authenticate and expects it in the
-- "token" metadata header on subsequent unary and streaming calls.
newtype Token = Token (Maybe BS.ByteString) deriving (Eq)

instance Show Token where
  show _ = "<etcd credentials>"

instance Default Token where
  def = Token Nothing

instance BuildMetadata Token where
  buildMetadata (Token value) = [CustomMetadata "token" token | Just token <- [value]]

-- Match clientv3.WithRequireLeader for Watch and LeaseKeepAlive: a member
-- that loses its Raft leader must terminate these long-lived streams.
newtype StreamHeaders = WithRequireLeader Token deriving (Show)

instance Default StreamHeaders where
  def = WithRequireLeader def

instance BuildMetadata StreamHeaders where
  buildMetadata (WithRequireLeader token) =
    CustomMetadata "hasleader" "true" : buildMetadata token

data Headers = Headers deriving (Show)

instance ParseMetadata Headers where
  parseMetadata _ = pure Headers

type instance RequestMetadata (Protobuf P.Auth method) = Token

type instance RequestMetadata (Protobuf P.KV method) = Token

type instance RequestMetadata (Protobuf P.Lease "leaseGrant") = Token

type instance RequestMetadata (Protobuf P.Lease "leaseRevoke") = Token

type instance RequestMetadata (Protobuf P.Lease "leaseKeepAlive") = StreamHeaders

type instance RequestMetadata (Protobuf P.Watch method) = StreamHeaders

type instance RequestMetadata (Protobuf P.Maintenance "status") = Token

type instance ResponseInitialMetadata (Protobuf P.Auth method) = Headers

type instance ResponseInitialMetadata (Protobuf P.KV method) = Headers

type instance ResponseInitialMetadata (Protobuf P.Lease method) = Headers

type instance ResponseInitialMetadata (Protobuf P.Watch method) = Headers

type instance ResponseInitialMetadata (Protobuf P.Maintenance "status") = Headers

type instance ResponseTrailingMetadata (Protobuf P.Auth method) = Headers

type instance ResponseTrailingMetadata (Protobuf P.KV method) = Headers

type instance ResponseTrailingMetadata (Protobuf P.Lease method) = Headers

type instance ResponseTrailingMetadata (Protobuf P.Watch method) = Headers

type instance ResponseTrailingMetadata (Protobuf P.Maintenance "status") = Headers

data Client = Client
  { connection :: G.Connection,
    endpoint :: Endpoint,
    selectedAddress :: String,
    clusterId :: ClusterId,
    currentToken :: MVar Token,
    authenticate :: Login,
    timeouts :: Timeouts,
    -- Set once a call on the connection was cut short; see `guarded`.
    abandoned :: IORef Bool
  }

data Login = Login
  { -- No later login may reuse this token.
    forget :: Token -> IO (),
    counted :: Meter,
    signIn :: Maybe ClusterId -> IO () -> G.Connection -> IO (ClusterId, Token)
  }

-- etcd hashes the password for every login, which takes it tens of
-- milliseconds of CPU, and each lease, watch and late transaction has a
-- connection of its own. A fresh token serves those that follow. The limit
-- lies well below etcd's, so that a stream gets a token that lasts.
data Session = Session {account :: Proto P.AuthenticateRequest, member :: ClusterId, granted :: Token, reusableUntil :: Word64}

data Sessions = Sessions {session :: TVar (Maybe Session), signingIn :: TVar Bool, meter :: Meter}

data DifferentCluster = DifferentCluster deriving (Show)

instance Exception DifferentCluster where
  displayException _ = "etcd endpoint belongs to a different cluster"

responseCluster :: Maybe ClusterId -> Maybe P.ResponseHeader -> IO ClusterId
responseCluster expected header = do
  let missing = fail "etcd response is missing its cluster header"
  actual <- maybe missing (pure . ClusterId . (^. #clusterId)) header
  forM_ expected $ \cluster -> unless (actual == cluster) $ throwIO DifferentCluster
  pure actual

checkCluster :: Client -> Maybe P.ResponseHeader -> IO ()
checkCluster client = void . responseCluster (Just (clusterId client))

data Timeouts = Timeouts {commandSeconds, transactionSeconds :: Int}

connect :: Timeouts -> Maybe ClusterId -> Server -> (Client -> IO a) -> IO a
connect limits expected server use = prepare server >>= \connector -> open limits expected connector use

-- The endpoint cache belongs to the configured cluster. Connections retain
-- independent credentials and cluster checks, including after a failed dial.
data Connector = Connector Endpoint Server Sessions

prepare :: Server -> IO Connector
prepare server@(Server url _ _ _) = do
  target <- maybe (fail "Expected a single HTTP or HTTPS etcd endpoint") pure (parseServer url)
  route <- makeEndpoint target
  Connector route server <$> (Sessions <$> newTVarIO Nothing <*> newTVarIO False <*> newMeter)

usage :: Connector -> STM Usage
usage (Connector _ _ sessions) = usageOf (meter sessions)

clientMeter :: Client -> Meter
clientMeter = counted . authenticate

open :: Timeouts -> Maybe ClusterId -> Connector -> (Client -> IO a) -> IO a
open limits expected (Connector route server sessions) use = do
  login <- authenticateWith (commandSeconds limits) server sessions
  withAuthenticated limits route expected Nothing login use

authenticateWith :: Int -> Server -> Sessions -> IO Login
authenticateWith seconds (Server _ username passwordFile alternate) sessions = do
  -- Unusable credentials fail the connection at once. Each login reads the
  -- file again, so a new password applies without a restart.
  _ <- credentials passwordFile
  pure . Login forgotten (meter sessions) $ \expected beforeSend channel -> do
    request <- credentials passwordFile
    let empty' = Proxy @(Protobuf P.KV "txn")
        -- Auth-enabled etcd requires a user for Maintenance.Status. An empty
        -- transaction reads and writes no keys and returns the member's cluster
        -- header before we disclose the password or a token on this channel.
        reached = do
          probe <- unaryRPC beforeSend channel seconds def empty' defMessage
          responseCluster expected (getProto probe ^. #maybe'header)
        fresh = do
          now <- getMonotonicTimeNSec
          let countLogin = count (meter sessions) $ \used -> used {newLogins = newLogins used + 1}
              attempt candidate fallback =
                unaryRPC beforeSend channel seconds def (Proxy @(Protobuf P.Auth "authenticate")) candidate `catch` \err ->
                  if etcdError err GrpcInvalidArgument "etcdserver: authentication failed, invalid user ID or password"
                    then countLogin >> fallback err
                    else throwIO err
          -- If RBAC deployed first our password moved to the other login.
          -- If we deployed first our previous password still works on the
          -- primary login. Never retry a transport or permission error.
          response <- attempt request $ \err -> case alternate of
            Nothing -> throwIO err
            Just (other, previous) -> do
              prior <- credentials previous
              let secondary = attempt (request & #name .~ T.pack other) throwIO
              if prior == request then secondary else attempt prior (const secondary)
          countLogin
          cluster <- responseCluster expected (getProto response ^. #maybe'header)
          let text = response ^. #token
              token = Token (Just (T.encodeUtf8 text))
          when (T.null text) $ fail "etcd returned an empty authentication token"
          atomically (writeTVar (session sessions) (Just (Session request cluster token (now + 60000000000))))
          pure (cluster, token)
    bracket (claim request) (either release (const (pure ()))) $ \case
      Right s -> do
        cluster <- reached
        if cluster == member s
          then do
            count (meter sessions) $ \used -> used {reusedLogins = reusedLogins used + 1}
            pure (cluster, granted s)
          else fresh
      Left _ -> when (isJust expected) (void reached) >> fresh
  where
    forgotten token = atomically (modifyTVar' (session sessions) (mfilter ((/= token) . granted)))
    -- A usable session, or whether this login is the one that others wait
    -- for. They do not wait long, as it may be at an address that does not
    -- answer.
    claim request = do
      late <- registerDelay 2000000
      now <- getMonotonicTimeNSec
      atomically $ do
        known <- mfilter (\s -> account s == request && now < reusableUntil s) <$> readTVar (session sessions)
        busy <- readTVar (signingIn sessions)
        case known of
          Just s -> pure (Right s)
          Nothing
            | busy -> readTVar late >>= check >> pure (Left False)
            | otherwise -> Left True <$ writeTVar (signingIn sessions) True
    release ours = when ours (atomically (writeTVar (signingIn sessions) False))
    credentials path = do
      bytes <- BS.dropWhileEnd (\c -> c == 10 || c == 13) <$> readRegularFile path
      password <- either (const $ fail "Invalid etcd password encoding") pure (T.decodeUtf8' bytes)
      when (null username || T.null password || T.any (== '\0') password) $
        fail "Invalid etcd credentials"
      pure (defMessage & #name .~ T.pack username & #password .~ password)

-- grpc-proxy can preserve an upstream etcd error's description while
-- reporting UNKNOWN as its status. Only match the specific server error.
etcdError :: GrpcException -> GrpcError -> T.Text -> Bool
etcdError err code message =
  grpcError err `elem` [code, GrpcUnknown] && grpcErrorMessage err == Just message

data Target = Target {targetHost :: String, serverAt :: String -> G.Server}

parseServer :: String -> Maybe Target
parseServer url = do
  uri <- parseURI url
  auth <- uriAuthority uri
  guard (null (uriUserInfo auth))
  guard (uriPath uri `elem` ["", "/"] && null (uriQuery uri) && null (uriFragment uri))
  (dialHost, name, authorityHost) <- case uriRegName auth of
    '[' : rest -> do
      -- The URI parser accepts an IPv6 zone as %25 followed by a ZoneID.
      -- Only the local socket needs the decoded interface name or index.
      let dial = unEscapeString (takeWhile (/= ']') rest)
          address = takeWhile (/= '%') dial
      IPv6 _ <- numericHostIP dial
      pure (dial, address, "[" ++ address ++ "]")
    host -> (host, host, host) <$ parseHost host
  -- Direct HTTPS is intentionally best-effort; the local proxy is the normal
  -- path. Stock grapesy verifies against the system store and the authority,
  -- so the HTTPS authority carries no port.
  let secure = G.ServerSecure (G.ValidateServer G.certStoreFromSystem) SslKeyLogNone
  (defaultPort, makeServer, authority) <- case uriScheme uri of
    "http:" -> Just (80, G.ServerInsecure, authorityHost ++ uriPort auth)
    "https:" -> Just (443, secure, name)
    _ -> Nothing
  port <- case uriPort auth of
    "" -> Just defaultPort
    ':' : value -> either (const Nothing) Just (parsePort value)
    _ -> Nothing
  let server ip = makeServer (G.Address ip (fromIntegral port) (Just authority))
  pure (Target dialHost server)

-- Only the dial host is resolved again. HTTP/2 and TLS keep the configured
-- name when the endpoint changes address.
data Endpoint = Endpoint
  { dialHost :: String,
    atAddress :: String -> G.Server,
    knownAddresses :: TVar (Maybe DnsAnswer),
    resolving :: MVar ()
  }

data DnsAnswer = DnsAnswer
  { lookupStarted :: Word64,
    validUntil :: Word64,
    advertised :: [String],
    preferred :: Maybe String
  }

makeEndpoint :: Target -> IO Endpoint
makeEndpoint target = Endpoint (targetHost target) (serverAt target) <$> newTVarIO Nothing <*> newMVar ()

resolve :: String -> IO [String]
resolve host = do
  -- NSS modules may block inside libc beyond a Haskell timeout. Run the
  -- system lookup in a child so cancellation can kill and reap it.
  let arguments = ["--no-addrconfig", "--", "ahosts", host]
  (status, bytes) <- readProcessBytes CloseStderr "/usr/bin/getent" arguments
  unless (status == ExitSuccess) $ fail "Could not resolve etcd endpoint"
  let addrs =
        [ addr
        | line <- B8.lines bytes,
          raw : "STREAM" : _ <- [B8.words line],
          let addr = B8.unpack raw,
          isJust (numericHostIP addr)
        ]
  when (null addrs) $ fail "etcd endpoint has no addresses"
  pure (nub addrs)

-- Race only dial, TLS and Authenticate. The application runs once, after
-- losing connections close. A pinned quorum probe uses exactly its watch's IP.
withAuthenticated ::
  Timeouts -> Endpoint -> Maybe ClusterId -> Maybe String -> Login -> (Client -> IO a) -> IO a
withAuthenticated limits route expected pinned login use =
  bracket (newIORef []) closeAll $ \opened -> do
    let dial address = mask $ \restore -> do
          -- Replacing a socket requires a fresh login and cluster check.
          -- A dropped transaction must return to its owner for reconciliation.
          let verify = requireAddress route address
              dialParams = def {G.connReconnectPolicy = G.ReconnectPolicy (pure G.DontReconnect)}
          channel <- G.openConnection dialParams (atAddress route address)
          credential <-
            restore (signIn login expected verify channel) `onException` G.closeConnection channel
          key <- newUnique
          atomicModifyIORef' opened (\cs -> ((key, channel) : cs, ()))
          pure (key, address, channel, credential)
    (winner, address, conn, (cluster, token)) <-
      deadline (commandSeconds limits) $
        selectAddress (commandSeconds limits) route pinned dial
    -- selectAddress has joined every dial. A first close signals grapesy
    -- without waiting, but a second close on the same connection blocks.
    mask_ $ do
      losers <- atomicModifyIORef' opened (partition ((== winner) . fst))
      mapM_ (G.closeConnection . snd) losers
    credential <- newMVar token
    abandoned <- newIORef False
    use (Client conn route address cluster credential login limits abandoned)
  where
    closeAll opened = readIORef opened >>= mapM_ (G.closeConnection . snd)

-- Many registrations and watches dial together. Coalesce NSS calls for
-- the same endpoint within the refresh interval. A failed lookup never
-- extends the five-second fallback for a previous answer.
refreshInterval :: Int
refreshInterval = 500000

refreshAddresses :: Endpoint -> IO ()
refreshAddresses route = withMVar (resolving route) $ \_ -> do
  now <- getMonotonicTimeNSec
  known <- readTVarIO (knownAddresses route)
  unless (maybe False (\answer -> now < lookupStarted answer + fromIntegral refreshInterval * 1000) known) $ do
    ips <- resolve (dialHost route)
    finished <- getMonotonicTimeNSec
    atomically $ modifyTVar' (knownAddresses route) $ \old ->
      Just (DnsAnswer now (finished + 5000000000) ips (mfilter (`elem` ips) (old >>= preferred)))

advertises :: Word64 -> String -> DnsAnswer -> Bool
advertises now ip answer = now < validUntil answer && ip `elem` advertised answer

validAt :: Word64 -> DnsAnswer -> Bool
validAt now = (> now) . validUntil

unavailable :: T.Text -> GrpcException
unavailable message = GrpcException GrpcUnavailable (Just message) Nothing []

addressUnavailable :: GrpcException
addressUnavailable = unavailable "etcd dial address is no longer advertised"

-- TCP, TLS or HTTP/2 startup may have waited across a DNS change. Check the
-- shared answer immediately before sending the initial login.
requireAddress :: Endpoint -> String -> IO ()
requireAddress route ip =
  when (isNothing (numericHostIP (dialHost route))) $ do
    now <- getMonotonicTimeNSec
    known <- readTVarIO (knownAddresses route)
    unless (maybe False (advertises now ip) known) $ throwIO addressUnavailable

-- A login in flight to one address, and its outcome.
type Dial a = Async (String, Either SomeException a)

-- Races logins to the advertised addresses, staggered, and returns the first
-- that succeeds while its address is still advertised. That address becomes
-- the preferred one.
selectAddress :: Int -> Endpoint -> Maybe String -> (String -> IO a) -> IO a
selectAddress seconds route pinned dial
  | isJust (numericHostIP host) = dial host
  | otherwise = do
      start <- getMonotonicTimeNSec
      known <- readTVarIO cache
      let end = start + fromIntegral seconds * 1000000000
      withResolver route (acquire end (isJust known && isNothing pinned) [] [] 0)
  where
    host = dialHost route
    cache = knownAddresses route
    attempt ip = (ip,) <$> tryJust (\e -> e <$ guard (candidateUnavailable e)) (dial ip)
    without ip = filter ((/= ip) . fst)

    acquire end retryUnavailable live failed nextDial = do
      now <- getMonotonicTimeNSec
      when (now >= end) $ throwIO rpcTimedOut
      known <- readTVarIO cache
      let again = acquire end retryUnavailable
      case mfilter (validAt now) known of
        Nothing -> do
          mapConcurrently_ (cancel . snd) live
          atomically $ readTVar cache >>= check . maybe False (validAt now)
          again [] [] 0
        Just answer -> do
          candidates <- either throwIO pure (candidatesFor pinned answer)
          -- Preserve an in-flight login while its address is still advertised,
          -- even when another address appears, disappears or changes order.
          let retained ip = ip `elem` candidates
              (active, removed) = partition (retained . fst) live
              errors = filter (retained . fst) failed
              tried = map fst active ++ map fst errors
              untried = filter (`notElem` tried) (NE.toList candidates)
              stagger = min 250000000 ((end - now) `div` (2 * fromIntegral (NE.length candidates)))
          mapConcurrently_ (cancel . snd) removed
          case (untried, active, errors) of
            (ip : _, _, _) | null active || now >= nextDial -> do
              withAsync (attempt ip) $ \worker ->
                again ((ip, worker) : active) errors (now + stagger)
            ([], [], (_, err) : _)
              | retryUnavailable -> threadDelay 250000 >> again [] [] 0
              | otherwise -> throwIO err
            _ -> do
              -- Wake for the next candidate, a DNS replacement/expiry, or a
              -- completed login. Failed dials release the next one immediately.
              let expiry = validUntil answer
                  wake = if null untried then expiry else min nextDial expiry
              event <- awaitDial cache answer (wake - now) (map snd active)
              case event of
                Just (ip, Left err) -> again (without ip active) ((ip, err) : errors) 0
                Just (ip, Right value) -> do
                  accepted <- prefer cache ip
                  if accepted then pure value else again (without ip active) errors 0
                Nothing -> again active errors nextDial

-- Resolves the endpoint every half second while the action runs. Starts NSS
-- first. If it stalls, a recent answer can still renew a lease. With no usable
-- answer, the action waits for the lookup itself.
withResolver :: Endpoint -> IO a -> IO a
withResolver route action = withAddressRefresh (refreshAddresses route) $ \first -> do
  initial <- timeout 250000 first
  now <- getMonotonicTimeNSec
  available <- readTVarIO (knownAddresses route)
  case initial of
    Just (Left err) | not (maybe False (validAt now) available) -> throwIO err
    _ -> action

-- A cancelled NSS lookup may report a pipe or process cleanup error.
-- Only the lookup runs in that child. Cancelling the loop while it waits
-- joins the child once, even if the child turns cancellation into an IOError.
withAddressRefresh :: IO () -> (IO (Either IOError ()) -> IO a) -> IO a
withAddressRefresh lookupAddresses use = do
  first <- newEmptyMVar
  let refresh = forever $ do
        outcome <- withAsync lookupAddresses (tryIOError . wait)
        void $ tryPutMVar first outcome
        threadDelay refreshInterval
  withAsync refresh $ \resolver -> do
    link resolver
    use (readMVar first)

-- The pinned address, or every advertised one with the preferred one first.
candidatesFor :: Maybe String -> DnsAnswer -> Either GrpcException (NonEmpty String)
candidatesFor pinned answer = do
  let noAddresses = unavailable "etcd endpoint has no addresses"
  addresses <- maybe (Left noAddresses) Right (NE.nonEmpty (advertised answer))
  case pinned of
    Just ip | ip `notElem` addresses -> Left addressUnavailable
    Just ip -> Right (ip :| [])
    Nothing -> Right (maybe addresses (`first` addresses) (preferred answer))
  where
    first ip addresses = ip :| delete ip (NE.toList addresses)

-- Waits up to the given nanoseconds for a finished dial. A newer DNS answer
-- ends the wait early with nothing.
awaitDial ::
  TVar (Maybe DnsAnswer) ->
  DnsAnswer ->
  Word64 ->
  [Dial a] ->
  IO (Maybe (String, Either SomeException a))
awaitDial cache answer nanos dials =
  join <$> timeout (fromIntegral (nanos `div` 1000)) (atomically (replaced `orElse` finished))
  where
    replaced = do
      latest <- readTVar cache
      check (maybe False ((> lookupStarted answer) . lookupStarted) latest)
      pure Nothing
    finished = Just . snd <$> waitAnySTM dials

-- Accepts a finished login only while its address is still advertised, and
-- makes that address the preferred one.
prefer :: TVar (Maybe DnsAnswer) -> String -> IO Bool
prefer cache ip = do
  finished <- getMonotonicTimeNSec
  atomically $ do
    latest <- readTVar cache
    case latest of
      Just current | advertises finished ip current -> do
        writeTVar cache (Just current {preferred = Just ip})
        pure True
      _ -> pure False

-- An address can accept TCP but return an availability error from Authenticate.
-- The shared deadline bounds candidates whose own RPC times out early.
candidateUnavailable :: SomeException -> Bool
candidateUnavailable cause
  | Just DifferentCluster <- fromException cause = True
  | Just err <- fromException cause = grpcError err `elem` [GrpcUnavailable, GrpcDeadlineExceeded]
  | Just err <- fromException cause = not (isUserError err || isPermissionError err)
  | Just err <- fromException cause = case err of
      HandshakeFailed reason -> closed reason
      PostHandshake reason -> closed reason
      Terminated _ _ reason -> closed reason
      Uncontextualized reason -> closed reason
      _ -> False
  | Just (G.ServerDisconnected inner _) <- fromException cause = withoutAnnotations inner (wrapped . toException)
  | otherwise = case fromException cause of
      Just H2.ConnectionIsClosed -> True
      Just H2.ConnectionIsTimeout -> True
      Just (H2.BadThingHappen inner) -> wrapped inner
      Just (H2.ConnectionErrorIsReceived code _ _) ->
        code `elem` [H2.NoError, H2.SettingsTimeout, H2.ConnectError]
      Just (H2.StreamErrorIsReceived H2.RefusedStream _) -> True
      _ -> False
  where
    closed reason = reason `elem` [Error_EOF, Error_TCP_Terminate]
    wrapped inner = case fromException inner of
      Just (KilledByThreadManager (Just original)) -> candidateUnavailable original
      _ -> candidateUnavailable inner

deadline :: Int -> IO a -> IO a
deadline seconds = deadlineMicros (seconds * 1000000)

deadlineMicros :: Int -> IO a -> IO a
deadlineMicros micros action = timeout micros action >>= maybe (throwIO rpcTimedOut) pure

rpcTimedOut :: GrpcException
rpcTimedOut = GrpcException GrpcDeadlineExceeded (Just "etcd RPC timed out") Nothing []

unaryRPC ::
  (SupportsClientRpc rpc, RequestMetadata rpc ~ Token) =>
  IO () -> G.Connection -> Int -> Token -> Proxy rpc -> Input rpc -> IO (Output rpc)
unaryRPC beforeSend conn seconds token method input =
  apart (G.withRPC conn params method) $ \call -> do
    beforeSend
    G.sendFinalInput call input
    fst <$> G.recvFinalOutput call
  where
    params =
      def
        { G.callRequestMetadata = token,
          G.callTimeout = Just (G.Timeout G.Second (G.TimeoutValue (fromIntegral seconds)))
        }

-- Retry only explicit authentication rejections. A disconnected transaction
-- may already have committed, so its caller must reconcile the result.
unary ::
  (SupportsClientRpc rpc, RequestMetadata rpc ~ Token) =>
  Client -> Proxy rpc -> Input rpc -> IO (Output rpc)
unary = unaryWith commandSeconds

unaryWith ::
  (SupportsClientRpc rpc, RequestMetadata rpc ~ Token) =>
  (Timeouts -> Int) -> Client -> Proxy rpc -> Input rpc -> IO (Output rpc)
unaryWith budget client method input = deadline seconds . guarded client $ do
  token <- readMVar (currentToken client)
  let call credential = unaryRPC (pure ()) (connection client) seconds credential method input
  call token `catch` \err -> do
    unless (staleToken err) $ throwIO err
    -- Concurrent callers that saw the same stale token log in once.
    updated <- modifyMVar (currentToken client) $ \current -> do
      fresh <- if current == token then forget (authenticate client) token >> login else pure current
      pure (fresh, fresh)
    call updated
  where
    seconds = budget (timeouts client)
    login = snd <$> signIn (authenticate client) (Just (clusterId client)) (pure ()) (connection client)

-- A call cut short, by a cancellation or a timeout, before grapesy has queued
-- its request breaks the connection: later calls on it hang, or rethrow the
-- cancellation, which callers let pass as their own. So no call follows one
-- cut short; the caller connects anew.
guarded :: Client -> IO a -> IO a
guarded client call = do
  broken <- readIORef (abandoned client)
  when broken $ throwIO connectionAbandoned
  call `catch` \(err :: SomeException) -> do
    when (isJust (fromException err :: Maybe SomeAsyncException)) $
      writeIORef (abandoned client) True
    throwIO err

connectionAbandoned :: GrpcException
connectionAbandoned = unavailable "etcd connection was given up after a call was cut short"

staleTokenErrors :: [(GrpcError, T.Text)]
staleTokenErrors =
  [ (GrpcUnauthenticated, "etcdserver: invalid auth token"),
    (GrpcInvalidArgument, "etcdserver: revision of auth store is old"),
    (GrpcInvalidArgument, "etcdserver: user name is empty")
  ]

-- etcd refused the request under the user's roles, so nothing was written.
-- The gRPC proxy reports it with code Unknown.
permissionDenied :: SomeException -> Bool
permissionDenied cause = case fromException cause of
  Just err -> etcdError err GrpcPermissionDenied "etcdserver: permission denied"
  Nothing -> False

staleToken :: GrpcException -> Bool
staleToken err = any (uncurry (etcdError err)) staleTokenErrors

-- A renewal is idempotent for one lease. A remote stream cancellation
-- (including grpc-proxy losing its upstream) can also be resumed.
retryLeaseStream :: SomeException -> Maybe ()
retryLeaseStream cause =
  guard $
    candidateUnavailable cause || case fromException cause of
      Just err -> staleToken err || grpcError err == GrpcCancelled
      Nothing -> case fromException cause of
        Just (ProtocolException TooFewOutputs {}) -> True
        _ -> False

-- etcd returns a gRPC status string in a rejected WatchCreate response.
-- grpc-proxy returns just the etcd error description in the same field.
expiredWatchReason :: T.Text -> Bool
expiredWatchReason reason =
  status `elem` prefixes && any ((== message) . snd) staleTokenErrors
  where
    (status, message) = T.breakOnEnd " desc = " reason
    prefixes =
      [ "",
        "rpc error: code = Unauthenticated desc = ",
        "rpc error: code = InvalidArgument desc = "
      ]

-- A watch can use the primary for quorum probes when both connections reached
-- the same address. After stream failover, probe that stream's selected route.
data WatchProbe = PrimaryProbe Client | PinnedProbe Client

withWatchProbe :: WatchProbe -> (Client -> IO a) -> IO a
withWatchProbe (PrimaryProbe primary) use = use primary
withWatchProbe (PinnedProbe selected) use =
  reconnect selected (Just (selectedAddress selected)) use

-- Each new socket must prove membership of the original client's cluster.
withSameCluster :: Client -> (Client -> IO a) -> IO a
withSameCluster client = reconnect client Nothing

reconnect :: Client -> Maybe String -> (Client -> IO a) -> IO a
reconnect client pinned =
  withAuthenticated limits (endpoint client) (Just (clusterId client)) pinned (authenticate client)
  where
    limits = timeouts client

stream ::
  (SupportsClientRpc rpc, RequestMetadata rpc ~ StreamHeaders) =>
  Client -> Proxy rpc -> (WatchProbe -> G.Call rpc -> IO a) -> IO a
stream client method use =
  withSameCluster client $ \streamClient -> do
    token <- readMVar (currentToken streamClient)
    let probe
          | selectedAddress client == selectedAddress streamClient = PrimaryProbe client
          | otherwise = PinnedProbe streamClient
        params = def {G.callRequestMetadata = WithRequireLeader token}
    -- etcd can also end a stream because it no longer accepts its token.
    outcome <- try (apart (G.withRPC (connection streamClient) params method) (use probe))
    unless (either (isJust . fromException @SomeAsyncException) (const False) outcome) $ forget (authenticate client) token
    either (throwIO @SomeException) pure outcome

-- Leaving G.withRPC can wait without bound on a connection that makes no
-- progress, as when etcd's proxy took a request right after a machine
-- started and never answered it. It would hold its caller past any deadline
-- or cancellation, without an error to log: a registration, for one, would
-- never be written. The call runs in a thread of its own. Its caller gets the
-- body's outcome before the call is released, and a caller that gives up
-- leaves the call behind. Its connection is then abandoned (see `guarded`).
apart :: ((call -> IO a) -> IO a) -> (call -> IO a) -> IO a
apart within body = mask $ \restore -> do
  outcome <- newEmptyMVar
  worker <-
    async $
      void
        ( within $ \call -> do
            result <- try (restore (body call))
            putMVar outcome result
            either (throwIO @SomeException) pure result
        )
        `catch` \(err :: SomeException) -> void (tryPutMVar outcome (Left err))
  restore (takeMVar outcome >>= either throwIO pure) `onException` forkIO (cancel worker)
