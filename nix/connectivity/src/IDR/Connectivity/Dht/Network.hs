{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Outbound-only Mainline DHT client (BEPs 5, 32, 43 and 44). A traversal
-- keeps its socket through the put because tokens belong to the requester.
-- It never answers queries or shares the machine's service socket.
module IDR.Connectivity.Dht.Network (Client (metrics, ipv6), new, onUplink, Result (..), exchange) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (forM, guard)
import Crypto.Random (getRandomBytes)
import Data.BEncode (BValue (..))
import Data.BEncode qualified as BE
import Data.BEncode.BDict qualified as D
import Data.Binary.Get (getByteString, runGetOrFail)
import Data.Bits (shiftL, shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as L
import Data.Containers.ListUtils (nubOrdOn)
import Data.Digest.CRC32C (crc32c)
import Data.Foldable (toList)
import Data.IORef
import Data.IP (IP (..), fromIPv4, fromIPv6b)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, isJust, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as S
import IDR.Common.Log (trySync)
import IDR.Connectivity.Dht.Record qualified as R
import IDR.Connectivity.Local (LocalNetwork, addressOK, publicAddress)
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import Network.Socket
import Network.Socket.ByteString (recvFrom, sendAllTo)
import System.Timeout (timeout)

type Node = (ByteString, Contact)

type Fields = Map ByteString BValue

data Client = Client
  { config :: DhtConfig,
    network :: LocalNetwork,
    metrics :: T.Telemetry,
    nodeId :: ByteString,
    ipv6 :: Bool,
    cache :: IORef (Double, [Node])
  }

new :: DhtConfig -> LocalNetwork -> T.Telemetry -> Bool -> IO Client
new config net metrics v6 = Client config net metrics <$> getRandomBytes 20 <*> pure v6 <*> newIORef (0, [])

-- Some nodes require BEP 42 IDs. Use the external IP already observed
-- for this uplink, keeping the rest random and unrelated to IDR keys.
onUplink :: Client -> Advert -> Client
onUplink client ad = case addresses Mapped ++ addresses Local of
  [] -> client
  ip : _ -> client {nodeId = prefix ip <> B.drop 3 seed}
  where
    addresses kind = [c.address | Candidate k c <- ad.candidates, k == kind, isV6 c.address == client.ipv6, publicAddress client.network c.address]
    seed = client.nodeId
    masked (IPv4 ip) = zipWith (.&.) (fromIPv4 ip) [3, 15, 63, 255]
    masked (IPv6 ip) = zipWith (.&.) (fromIPv6b ip) [1, 3, 7, 15, 31, 63, 127, 255]
    prefix ip =
      let input = B.pack (map fromIntegral (masked ip))
          head' = B.head input .|. (B.last seed `shiftL` 5)
          crc = crc32c (B.cons head' (B.tail input))
          byte n = fromIntegral (crc `shiftR` n)
       in B.pack [byte 24, byte 16, (byte 8 .&. 248) .|. (B.index seed 2 .&. 7)]

data Result = Unavailable | Refused | Stored | Invalid | Read !(Maybe (Integer, Advert))

exchange :: Client -> R.Slot -> Maybe Advert -> IO Result
exchange client slot update =
  T.operation client.metrics operation [T.Affected 1] outcome $ \work ->
    bracket (socket family Datagram defaultProtocol) close $ \sock -> do
      now <- bootTime
      (deadline, known) <- readIORef client.cache
      -- Keep a working route between lookups. At expiry try fresh
      -- referrals first, retaining the old route if all routers fail.
      let cached = [(now < deadline, pure known) | not (null known)]
          refresh node = T.stage work T.DhtBootstrap contacted (const (bootstrap client sock target node))
          fresh = [(False, refresh node) | node <- toList client.config.bootstrap]
          tryNext previous [] = writeIORef client.cache (0, []) >> pure previous
          tryNext previous ((reuse, discover) : rest) = do
            seeds <- discover
            replies <- if null seeds then pure [] else T.stage work T.DhtGet contacted (const (closest client sock target seeds))
            -- A node that issues a token can still refuse the write.
            finish work sock replies >>= \case
              Unavailable -> tryNext previous rest
              Refused -> tryNext Refused rest
              result -> do
                let live = map fst replies
                    retained = if reuse then take 128 (nubOrdOn fst (live ++ known)) else live
                writeIORef client.cache (if reuse then deadline else now + 600, retained)
                pure result
      tryNext Unavailable (if now < deadline then cached ++ fresh else fresh ++ cached)
  where
    family = if client.ipv6 then AF_INET6 else AF_INET
    operation = maybe T.DhtLookup (const T.DhtPublish) update
    target = R.target slot
    outcome Unavailable = T.Failed T.Unreachable
    outcome Refused = T.Failed T.Unreachable
    outcome _ = T.Succeeded

    finish _ _ [] = pure Unavailable
    finish work sock replies = do
      time <- R.clock
      -- Replicas usually return identical copies. Check the newest
      -- first and stop at the first verified record.
      let ordered = sortOn (Down . fst) [(n, fields) | (_, fields) <- replies, Just (BInteger n) <- [M.lookup "seq" fields]]
          latest = listToMaybe (mapMaybe (readItem slot time) ordered)
      case update of
        Nothing | not (null ordered) && not (isJust latest) -> pure Invalid
        Nothing -> pure $! Read latest
        Just ad -> do
          let sequence' = maybe time (max time . (+ 1) . fst) latest
          item <- R.seal slot sequence' ad
          let puts = take 8 [(c, store slot item token) | ((_, c), fields) <- replies, Just token <- [writeToken fields]]
          stored <- T.stage work T.DhtPut contacted (const (batch client sock "put" puts))
          pure (if null stored then Refused else Stored)

contacted :: [a] -> T.Outcome
contacted [] = T.Failed T.Unreachable
contacted _ = T.Succeeded

readItem :: R.Slot -> Integer -> (Integer, Fields) -> Maybe (Integer, Advert)
readItem slot time (serial, fields) = do
  guard (M.lookup "k" fields == Just (BString (R.key slot)))
  _ <- R.validFor time 0 serial
  BString value <- M.lookup "v" fields
  BString signature <- M.lookup "sig" fields
  (serial,) <$> R.open slot (R.Item serial value signature)

writeToken :: Fields -> Maybe ByteString
writeToken fields = do
  BString token <- M.lookup "token" fields
  guard (not (B.null token) && B.length token <= 128)
  pure token

store :: R.Slot -> R.Item -> ByteString -> Fields
store slot item token =
  M.fromList
    [ ("k", BString (R.key slot)),
      ("seq", BInteger item.serial),
      ("sig", BString item.signature),
      ("token", BString token),
      ("v", BString item.value)
    ]

-- Public routers may only implement find_node. Every node we store
-- with must first have answered a get for the exact key.
bootstrap :: Client -> Socket -> ByteString -> Bootstrap -> IO [Node]
bootstrap client sock target node = do
  let hints = defaultHints {addrFamily = if client.ipv6 then AF_INET6 else AF_INET, addrSocketType = Datagram}
  answer <- trySync (timeout 5000000 (getAddrInfo (Just hints) (Just node.domain) Nothing))
  let seeds = take 2 [Contact c.address node.port | Right (Just entries) <- [answer], a <- entries, Just c <- [contact (addrAddress a)], addressOK client.network c.address]
  responses <- batch client sock "find_node" [(seed, M.singleton "target" (BString target)) | seed <- seeds]
  pure (concatMap (referrals client . snd) responses ++ map fst responses)

-- Follow the nearest replies until the eight closest responsive
-- nodes are known. Neither silence nor an endless chain of referrals
-- can keep a lookup alive indefinitely.
closest :: Client -> Socket -> ByteString -> [Node] -> IO [(Node, Fields)]
closest client sock target = go S.empty []
  where
    distance (ident, _) = B.packZipWith xor target ident
    go seen answers nodes = do
      let ordered = sortOn distance (nubOrdOn fst nodes)
          reached = sortOn (distance . fst) answers
          cutoff = distance . fst <$> listToMaybe (drop 7 reached)
          todo = take (min 4 (48 - S.size seen)) [c | n@(_, c) <- nubOrdOn snd ordered, S.notMember c seen, maybe True (distance n <) cutoff]
      if null todo
        then pure reached
        else do
          replies <- batch client sock "get" [(c, M.singleton "target" (BString target)) | c <- todo]
          let visited = S.union seen (S.fromList todo)
              newer = concatMap (referrals client . snd) replies
              storage = filter (isJust . writeToken . snd) replies
          go visited (storage ++ answers) (newer ++ ordered)

-- A stranger may refer us only to public unicast addresses. Private
-- bootstrap nodes are contacted solely when configured explicitly.
referrals :: Client -> Fields -> [Node]
referrals client fields = case M.lookup (if v6 then "nodes6" else "nodes") fields of
  Just (BString bytes) -> take 16 (parse (L.fromStrict bytes))
  _ -> []
  where
    v6 = client.ipv6
    parse bytes = case runGetOrFail ((,) <$> getByteString 20 <*> R.getContact v6) bytes of
      Right (rest, _, node@(_, c)) | publicAddress client.network c.address -> node : parse rest
      Right (rest, _, _) -> parse rest
      Left _ -> []

dict :: Fields -> BValue
dict = BDict . D.fromAscList . M.toAscList

reply :: ByteString -> Maybe (ByteString, Maybe (ByteString, Fields))
reply bytes = do
  Right (BDict root) <- pure (BE.decode bytes)
  let fields = M.fromList (D.toAscList root)
  BString transaction <- M.lookup "t" fields
  case M.lookup "y" fields of
    Just (BString "e") -> pure (transaction, Nothing)
    Just (BString "r") -> do
      BDict response <- M.lookup "r" fields
      let values = M.fromList (D.toAscList response)
      BString ident <- M.lookup "id" values
      guard (B.length ident == 20)
      pure (transaction, Just (ident, values))
    _ -> Nothing

batch :: Client -> Socket -> ByteString -> [(Contact, Fields)] -> IO [(Node, Fields)]
batch _ _ _ [] = pure []
batch client sock method requests = do
  threadDelay 100000
  sent <- forM requests $ \(dest, args) -> do
    tx <- getRandomBytes 8
    let packet =
          L.toStrict $
            BE.encode $
              dict $
                M.fromList
                  [ ("a", dict (M.insert "id" (BString client.nodeId) args)),
                    ("q", BString method),
                    ("ro", BInteger 1),
                    ("t", BString tx),
                    ("y", BString "q")
                  ]
    delivered <- trySync (sendAllTo sock packet (socketAddress dest))
    case delivered of
      Left _ -> pure Nothing
      Right () -> T.dhtTraffic client.metrics T.Transmit (B.length packet) >> pure (Just (tx, dest))
  now <- bootTime
  collect (now + 1.5) (M.fromList (catMaybes sent)) []
  where
    collect deadline pending results
      | M.null pending = pure results
      | otherwise = do
          now <- bootTime
          let remaining = floor ((deadline - now) * 1e6)
          input <- if remaining <= 0 then pure Nothing else timeout remaining (recvFrom sock 2049)
          case input of
            Nothing -> pure results
            Just (bytes, from) -> do
              T.dhtTraffic client.metrics T.Receive (B.length bytes)
              case contact from of
                Just c
                  | c `elem` pending,
                    B.length bytes <= 2048,
                    Just (tx, response) <- reply bytes,
                    M.lookup tx pending == Just c ->
                      let gather (ident, fields) = ((ident, c), fields) : results
                       in collect deadline (M.delete tx pending) (maybe results gather response)
                _ -> collect deadline pending results
