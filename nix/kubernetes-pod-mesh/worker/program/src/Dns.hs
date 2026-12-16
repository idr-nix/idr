{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Each attached Pod's own name server. It answers the mesh's names from the
-- peers that are installed in that Pod, and passes every other query on from
-- the Pod's own network, where Kubernetes policies apply to it.
module Dns (Resolver, numericAddress, View (..), Peer (..), emptyView, start, setView, stop) where

import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.Async (Async, async, cancel, forConcurrently_)
import Control.Concurrent.STM
import Control.Exception (bracket, finally)
import Control.Monad (forM_, forever, void, when)
import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Data.Bits (shiftL, (.|.))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as BC
import Data.Char (toLower)
import Data.IP (IPv6)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, listToMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import IDR.Common.Log (describe, logLine, trySync)
import Metrics
import Network.DNS qualified as D
import Network.Socket
import Network.Socket.ByteString (recv, recvFrom, sendAll, sendAllTo)
import System.Posix.Types (Fd (..))
import System.Random (randomRIO)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Peer = Peer {service :: Text, address :: IPv6, name :: Maybe Text, weight :: Maybe Int}
  deriving (Eq, Show)

-- What netd installed for one attachment.
data View = View {own :: Maybe Text, ownService :: Text, ownAddress :: Maybe IPv6, aliases :: Map Text Text, peers :: [Peer]}
  deriving (Eq, Show)

emptyView :: View
emptyView = View Nothing "" Nothing Map.empty []

instance FromJSON Peer where
  parseJSON = withObject "peer" $ \o -> Peer <$> o .: "service" <*> (o .: "address" >>= ip) <*> o .:? "name" <*> o .:? "weight"
    where
      ip = maybe (fail "Invalid mesh address") pure . readMaybe

instance FromJSON View where
  parseJSON = withObject "view" $ \o -> View <$> o .:? "name" <*> o .: "service" <*> fmap (>>= readMaybe) (o .:? "address") <*> o .:? "aliases" .!= Map.empty <*> o .:? "peers" .!= []

data Resolver = Resolver {view :: TVar View, worker :: Async (), release :: IO ()}

setView :: Resolver -> View -> IO ()
setView resolver = atomically . writeTVar resolver.view

stop :: Resolver -> IO ()
stop resolver = cancel resolver.worker `finally` resolver.release

-- Takes over the descriptors: the UDP and TCP listeners, then one upstream
-- socket per address family of the cluster's name servers.
start :: Metrics -> [Text] -> IO Socket -> IO () -> View -> [Fd] -> IO Resolver
start metrics servers connectTo done initial fds = do
  sockets <- mapM (\(Fd fd) -> mkSocket fd) fds
  view <- newTVarIO initial
  targets <- mapM (\s -> addrAddress <$> numeric s) servers
  pending <- newTVarIO IntMap.empty
  case sockets of
    udp : tcp : upstream@(_ : _) -> do
      let pick target = listToMaybe =<< Just [s | (s, family) <- zip upstream (familiesOf targets), family == familyOf target]
          env = Env {metrics, view, pending, targets = [(t, s) | t <- targets, Just s <- [pick t]], dial = connectTo}
      worker <- async $ forConcurrently_ (serveUdp env udp : serveTcp env tcp : map (collect env) upstream) $ \loop ->
        forever $ do
          result <- trySync loop
          either (logLine . ("Pod name server: " ++) . describe) pure result
          threadDelay 200000
      pure (Resolver view worker (mapM_ close sockets `finally` done))
    _ -> mapM_ close sockets >> fail "Incomplete name server sockets"

familyOf :: SockAddr -> Family
familyOf = \case
  SockAddrInet6 {} -> AF_INET6
  _ -> AF_INET

-- The order in which the helper opens them.
familiesOf :: [SockAddr] -> [Family]
familiesOf targets = [family | family <- [AF_INET, AF_INET6], family `elem` map familyOf targets]

numericAddress :: Text -> IO SockAddr
numericAddress ip = addrAddress <$> numeric ip

numeric :: Text -> IO AddrInfo
numeric ip =
  getAddrInfo (Just defaultHints {addrFlags = [AI_NUMERICHOST, AI_NUMERICSERV], addrSocketType = Datagram}) (Just (T.unpack ip)) (Just "53") >>= \case
    a : _ -> pure a
    [] -> fail "Invalid name server address"

data Env = Env
  { metrics :: Metrics,
    view :: TVar View,
    pending :: TVar (IntMap.IntMap (SockAddr, B.ByteString, TMVar B.ByteString)),
    targets :: [(SockAddr, Socket)],
    dial :: IO Socket
  }

most :: Int
most = 512

serveUdp :: Env -> Socket -> IO ()
serveUdp env sock = forever $ do
  (query, client) <- recvFrom sock 4096
  full <- (>= most) . IntMap.size <$> readTVarIO env.pending
  if full
    then count env.metrics "dns_queries_total" [("result", "dropped")]
    else
      void . flip forkFinally (const (pure ())) $
        local env (Just 512) query >>= \case
          Just reply -> sendAllTo sock reply client
          Nothing -> forward env query >>= mapM_ (\reply -> sendAllTo sock reply client)

serveTcp :: Env -> Socket -> IO ()
serveTcp env listener = do
  connections <- newTVarIO (0 :: Int)
  forever $ do
    atomically (readTVar connections >>= check . (< 32))
    (conn, _) <- accept listener
    atomically (modifyTVar' connections (+ 1))
    void $ forkFinally (session conn) (\_ -> close conn >> atomically (modifyTVar' connections (subtract 1)))
  where
    session conn = do
      query <- timeout 10000000 (message conn)
      forM_ (query >>= id) $ \q -> do
        reply <- answerTcp env q
        forM_ reply $ \r -> sendAll conn (framedMessage r)
        session conn

framedMessage :: B.ByteString -> B.ByteString
framedMessage body = B.pack [fromIntegral (B.length body `div` 256), fromIntegral (B.length body `mod` 256)] <> body

message :: Socket -> IO (Maybe B.ByteString)
message sock = do
  size <- exactly 2 ""
  case B.unpack <$> size of
    Just [high, low] -> exactly (fromIntegral high `shiftL` 8 .|. fromIntegral low) ""
    _ -> pure Nothing
  where
    exactly n acc
      | B.length acc == n = pure (Just acc)
      | otherwise = do
          part <- recv sock (n - B.length acc)
          if B.null part then pure Nothing else exactly n (acc <> part)

answerTcp :: Env -> B.ByteString -> IO (Maybe B.ByteString)
answerTcp env query =
  local env Nothing query >>= \case
    Just reply -> pure (Just reply)
    Nothing -> fmap (>>= id) . timeout 10000000 $ bracket env.dial close $ \sock ->
      sendAll sock (framedMessage query) >> message sock

-- Nothing when the name is not the mesh's.
local :: Env -> Maybe Int -> B.ByteString -> IO (Maybe B.ByteString)
local env limit query = case D.decode query of
  Right request
    | [D.Question name kind] <- D.question request,
      D.qOrR (D.flags (D.header request)) == D.QR_Query -> do
        view <- readTVarIO env.view
        case resolve view (canonical name) of
          Nothing -> pure Nothing
          Just found -> do
            chosen <- case found of
              Addresses addresses -> Addresses <$> weighted addresses
              other -> pure other
            count env.metrics "dns_queries_total" [("result", outcome found)]
            let size = fmap (\least -> D.ifEDNS (D.ednsHeader request) (max least (D.mapEDNS (D.ednsHeader request) (fromIntegral . D.ednsUdpSize) least)) least) limit
            pure (Just (respond size request name kind chosen))
  _ -> pure Nothing
  where
    outcome = \case
      Addresses _ -> "mesh"
      Unavailable -> "unavailable"
      Missing -> "missing"

data Found = Addresses [(IPv6, Int)] | Unavailable | Missing

canonical :: D.Domain -> Text
canonical = T.dropWhileEnd (== '.') . T.decodeLatin1 . BC.map toLower

-- Exact aliases come before wildcards and longer wildcards before shorter
-- ones, also when their service has no instance.
resolve :: View -> Text -> Maybe Found
resolve view name = case Map.lookup name view.aliases of
  Just service -> Just (serving service)
  Nothing -> case wildcards of
    (_, service) : _ -> Just (serving service)
    [] | name == "mesh" || ".mesh" `T.isSuffixOf` name -> Just (internal (T.splitOn "." name))
    [] -> Nothing
  where
    wildcards = sortOn (Down . T.length . fst) [(suffix, service) | (alias, service) <- Map.toList view.aliases, Just suffix <- [T.stripPrefix "*" alias], suffix `T.isSuffixOf` name, T.length name > T.length suffix]
    available service = [(p.address, w) | p <- view.peers, p.service == service, Just w <- [p.weight]]
    serving service = case available service of
      [] -> Unavailable
      found -> Addresses found
    internal = \case
      [service, "mesh"] | found@(_ : _) <- available service -> Addresses found
      -- Members find one another before they are ready.
      [label, service, "mesh"] | found@(_ : _) <- member label service -> Addresses found
      _ -> Missing
    member label service =
      [(p.address, 1) | p <- view.peers, p.service == service, p.name == Just label]
        ++ [(a, 1) | view.own == Just label, view.ownService == service, Just a <- [view.ownAddress]]

-- The first address takes the weights into account.
weighted :: [(IPv6, Int)] -> IO [(IPv6, Int)]
weighted = \case
  [] -> pure []
  found -> do
    ticket <- randomRIO (1, sum (map snd found))
    let (before, rest) = split ticket found
    pure (rest ++ before)
  where
    split n (x@(_, w) : xs)
      | n <= w || null xs = ([], x : xs)
      | otherwise = let (a, b) = split (n - w) xs in (x : a, b)
    split _ [] = ([], [])

respond :: Maybe Int -> D.DNSMessage -> D.Domain -> D.TYPE -> Found -> B.ByteString
respond limit request name kind found = D.encode (fit base)
  where
    flags = D.flags (D.header request)
    base =
      D.defaultResponse
        { D.header = D.DNSHeader (D.identifier (D.header request)) (D.flags (D.header D.defaultResponse)) {D.recDesired = D.recDesired flags, D.rcode = code},
          D.ednsHeader = D.ifEDNS (D.ednsHeader request) (D.EDNSheader D.defaultEDNS) D.NoEDNS,
          D.question = D.question request,
          D.answer = records,
          D.authority = [soa | null records]
        }
    (code, records) = case found of
      Addresses addresses -> (D.NoErr, [D.ResourceRecord name D.AAAA D.classIN 5 (D.RD_AAAA ip) | kind `elem` [D.AAAA, D.ANY], (ip, _) <- addresses])
      Unavailable -> (D.ServFail, [])
      Missing -> (D.NameErr, [])
    soa = D.ResourceRecord "mesh." D.SOA D.classIN 5 (D.RD_SOA "ns.mesh." "hostmaster@mesh." 1 30 30 3600 5)
    -- A compressed AAAA record takes 28 bytes.
    fit reply = case limit of
      Just size
        | B.length (D.encode reply) > size ->
            let room = max 1 ((size - B.length (D.encode reply {D.answer = []})) `div` 28)
                h = D.header reply
             in reply {D.answer = take room (D.answer reply), D.header = h {D.flags = (D.flags h) {D.trunCation = True}}}
      _ -> reply

-- Queries of all clients share a socket, so each gets an identifier of its
-- own towards the upstream, which also has to repeat the question.
forward :: Env -> B.ByteString -> IO (Maybe B.ByteString)
forward env query
  | B.length query < 12 = pure Nothing
  | otherwise = do
      reply <- go env.targets
      count env.metrics "dns_queries_total" [("result", if isJust reply then "forwarded" else "timeout")]
      pure (fmap ((B.take 2 query <>) . B.drop 2) reply)
  where
    asked = question query
    go [] = pure Nothing
    go ((target, sock) : rest) = do
      slot <- newEmptyTMVarIO
      ident <- claim target slot
      answered <- flip finally (atomically (modifyTVar' env.pending (IntMap.delete ident))) $ do
        sendAllTo sock (B.pack [fromIntegral (ident `div` 256), fromIntegral (ident `mod` 256)] <> B.drop 2 query) target
        timeout 2500000 (atomically (takeTMVar slot))
      maybe (go rest) (pure . Just) answered
    claim target slot = do
      ident <- randomRIO (0, 65535)
      free <- atomically $ do
        held <- readTVar env.pending
        let unused = IntMap.notMember ident held
        when unused (writeTVar env.pending (IntMap.insert ident (target, asked, slot) held))
        pure unused
      if free then pure ident else claim target slot

-- The question's bytes, which end after its name, type and class.
question :: B.ByteString -> B.ByteString
question packet = B.take (go 12 - 12) (B.drop 12 packet)
  where
    go offset = case B.indexMaybe packet offset of
      Just 0 -> offset + 5
      Just n | n < 64 -> go (offset + 1 + fromIntegral n)
      _ -> B.length packet

collect :: Env -> Socket -> IO ()
collect env sock = forever $ do
  (reply, source) <- recvFrom sock 65535
  when (B.length reply >= 12) $ do
    let ident = fromIntegral (B.index reply 0) * 256 + fromIntegral (B.index reply 1)
    atomically $ do
      held <- readTVar env.pending
      forM_ (IntMap.lookup ident held) $ \(target, asked, slot) ->
        when (source == target && BC.map toLower (question reply) == BC.map toLower asked) (void (tryPutTMVar slot reply))
