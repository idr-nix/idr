{-# LANGUAGE NoFieldSelectors #-}

-- The interface and its encrypted socket can live in different namespaces.
-- Read the actual endpoints (including roaming) without formatting any keys.
module IDR.Network.WireGuard
  ( Endpoint (..),
    Transport (..),
    Peer (..),
    readPeers,
    switchEndpoints,
    lookupTransport,
  ) where

#include <linux/rtnetlink.h>
#include <linux/wireguard.h>
#include <netinet/in.h>

import Control.Applicative ((<|>))
import Control.Monad (unless, when)
import Data.Binary.Get
import Data.Binary.Put
import Data.Bits ((.|.))
import Data.ByteString qualified as B
import Data.ByteString.Builder.Extra qualified as Builder
import Data.ByteString.Lazy qualified as L
import Data.IP (IP (..), fromIPv4, fromIPv6b, isMatchedTo, makeAddrRange)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, listToMaybe)
import Data.Word (Word16, Word32, Word64)
import IDR.Netlink qualified as NL
import IDR.Network.Config (Address (..))
import IDR.Network.Netlink (DeviceInfo (..))

-- Policy rules and multipath routes can select a different path for each
-- pair of UDP ports or firewall mark.
data Endpoint = Endpoint
  { remote :: IP,
    scope :: Int,
    port :: Word16,
    localPort :: Word16,
    mark :: Word32
  } deriving (Eq, Ord, Show)

data Peer = Peer
  { key :: B.ByteString,
    endpoint :: Maybe Endpoint,
    destinations :: [IP],
    hostsOnly :: Bool,
    received :: Word64,
    sent :: Word64,
    keepalive :: Word16
  } deriving (Eq)

data Transport = Transport
  { output :: Int,
    source :: Maybe IP,
    gateway :: Maybe IP,
    onLink :: Bool,
    mtu :: Int
  } deriving (Eq, Ord, Show)

readPeers :: String -> IO [Peer]
readPeers name = do
  parts <- NL.wireGuardDevice name $ do
    attrs <- NL.attributes
    port <- NL.readAttr getWord16host #{const WGDEVICE_A_LISTEN_PORT} attrs
    mark <- NL.readAttr getWord32host #{const WGDEVICE_A_FWMARK} attrs
    entries <- fromMaybe [] <$> NL.readAttr NL.attributeList #{const WGDEVICE_A_PEERS} attrs
    (port, mark,) <$> mapM (parsePeer . snd) entries
  case parts of
    (Just port, mark, _) : _ -> do
      let complete p = p {endpoint = fmap (\e -> e {localPort = port, mark = fromMaybe 0 mark}) p.endpoint}
      pure (map complete (M.elems (M.fromListWith join [ (p.key, p) | (_, _, ps) <- parts, p <- ps ])))
    _ -> fail ("Missing WireGuard device " ++ name)
 where
  -- Continuations repeat the public key and carry more allowed IPs.
  join rest first = first
    { destinations = rest.destinations ++ first.destinations,
      hostsOnly = rest.hostsOnly && first.hostsOnly
    }

parsePeer :: B.ByteString -> Get Peer
parsePeer bytes = do
  attrs <- NL.decode NL.attributes bytes
  key <- maybe (fail "Missing WireGuard peer key") pure (M.lookup #{const WGPEER_A_PUBLIC_KEY} attrs)
  unless (B.length key == 32) (fail "Invalid WireGuard public key")
  endpoint <- NL.readAttr parseEndpoint #{const WGPEER_A_ENDPOINT} attrs
  received <- fromMaybe 0 <$> NL.readAttr getWord64host #{const WGPEER_A_RX_BYTES} attrs
  sent <- fromMaybe 0 <$> NL.readAttr getWord64host #{const WGPEER_A_TX_BYTES} attrs
  keepalive <- fromMaybe 0 <$> NL.readAttr getWord16host #{const WGPEER_A_PERSISTENT_KEEPALIVE_INTERVAL} attrs
  ranges <- fromMaybe [] <$> NL.readAttr NL.attributeList #{const WGPEER_A_ALLOWEDIPS} attrs
  addresses <- catMaybes <$> mapM (allowed . snd) ranges
  pure (Peer (B.copy key) endpoint addresses (length addresses == length ranges) received sent keepalive)
 where
  allowed item = do
    attrs <- NL.decode NL.attributes item
    Just family <- NL.readAttr getWord16host #{const WGALLOWEDIP_A_FAMILY} attrs
    Just bits <- NL.readAttr getWord8 #{const WGALLOWEDIP_A_CIDR_MASK} attrs
    let af = fromIntegral family
    if (af == NL.ipv6 && bits == 128) || (af == NL.ipv4 && bits == 32)
      then NL.readAttr (NL.address af) #{const WGALLOWEDIP_A_IPADDR} attrs
      else pure Nothing
  parseEndpoint = do
    family <- getWord16host
    port <- getWord16be
    case family of
      #{const AF_INET} -> do
        host <- NL.address NL.ipv4
        skip 8
        pure (Endpoint host 0 port 0 0)
      #{const AF_INET6} -> do
        skip 4
        host <- NL.address NL.ipv6
        scope <- fromIntegral <$> getWord32host
        pure (Endpoint host scope port 0 0)
      _ -> fail "Unknown WireGuard endpoint family"

-- Move existing peers to other endpoints. The remote end learns of the move
-- from authenticated traffic, which a quiet peer would not send. Turning the
-- keepalive interval on makes the kernel send a keepalive, or a handshake
-- without a session, at once. Naming the peer twice in a request does this
-- and keeps its interval, without a state in between that others can see.
switchEndpoints :: String -> [(Peer, IP)] -> IO ()
switchEndpoints name = NL.updateWireGuard name . map request . batches
 where
  -- The list of peers is an attribute, limited to 64 KiB.
  batches [] = []
  batches peers = let (now, later) = splitAt 256 peers in now : batches later
  request peers = nested #{const WGDEVICE_A_PEERS} (mapM_ peer peers)
  peer (p, remote) = do
    let port = maybe 0 (.port) p.endpoint
        (before, after) = if p.keepalive == 0 then (25, 0) else (0, p.keepalive)
    entry p before (attr #{const WGPEER_A_ENDPOINT} (socketAddress remote port))
    entry p after (pure ())
  entry p interval more = nested 0 $ do
    attr #{const WGPEER_A_PUBLIC_KEY} (putByteString p.key)
    attr #{const WGPEER_A_FLAGS} (putWord32host #{const WGPEER_F_UPDATE_ONLY})
    () <- more
    attr #{const WGPEER_A_PERSISTENT_KEEPALIVE_INTERVAL} (putWord16host interval)
  nested kind = attr (kind .|. #{const NLA_F_NESTED})
  socketAddress remote port = case remote of
    IPv4 ip -> do
      putWord16host #{const AF_INET}
      putWord16be port
      mapM_ (putWord8 . fromIntegral) (fromIPv4 ip)
      putWord64host 0
    IPv6 ip -> do
      putWord16host #{const AF_INET6}
      putWord16be port
      putWord32host 0
      mapM_ (putWord8 . fromIntegral) (fromIPv6b ip)
      putWord32host 0

-- These route requests and their nested attributes fit in a small
-- builder buffer. The builder can still grow for a larger request.
encode :: Put -> L.ByteString
encode = Builder.toLazyByteStringWith (Builder.untrimmedStrategy 128 128) L.empty . execPut

attr :: Word16 -> Put -> Put
attr kind body = do
  let bytes = encode body
      size = L.length bytes + 4
  putWord16host (fromIntegral size)
  putWord16host kind
  putLazyByteString bytes
  putByteString (B.replicate (fromIntegral ((-size) `mod` 4)) 0)

-- RTM_GETROUTE returns the kernel's choice, including PMTU exceptions,
-- which may be smaller than both the configured route and the device.
lookupTransport :: NL.RouteLookup (Maybe Transport) -> Map Int DeviceInfo -> Endpoint -> IO (Maybe Transport)
lookupTransport request devices e = do
  let (af, dst) = case e.remote of
        IPv4 ip -> (NL.ipv4, B.pack (map fromIntegral (fromIPv4 ip)))
        IPv6 ip -> (NL.ipv6, B.pack (map fromIntegral (fromIPv6b ip)))
      query = L.toStrict . encode $ do
        putWord8 af
        putWord8 (fromIntegral (8 * B.length dst))
        putByteString (B.replicate 10 0)
        attr #{const RTA_DST} (putByteString dst)
        when (e.scope /= 0) $ attr #{const RTA_OIF} (putWord32host (fromIntegral e.scope))
        attr #{const RTA_MARK} (putWord32host e.mark)
        attr #{const RTA_IP_PROTO} (putWord8 #{const IPPROTO_UDP})
        attr #{const RTA_SPORT} (putWord16be e.localPort)
        attr #{const RTA_DPORT} (putWord16be e.port)
  found <- request query $ do
    skip 7
    kind <- getWord8
    skip 4
    attrs <- NL.attributes
    source <- NL.readAttr (NL.address af) #{const RTA_PREFSRC} attrs
    gateway <- NL.readAttr (NL.address af) #{const RTA_GATEWAY} attrs
    nextHop <- NL.readAttr (getWord16host >>= NL.address . fromIntegral) #{const RTA_VIA} attrs
    via <- NL.number #{const RTA_OIF} attrs
    metrics <- fromMaybe M.empty <$> NL.readAttr NL.attributes #{const RTA_METRICS} attrs
    mtu <- NL.number #{const RTAX_MTU} metrics
    pure $ do
      index <- via
      device <- M.lookup index devices
      let sameNetwork (Address (IPv4 local) bits) | IPv4 ip <- e.remote = ip `isMatchedTo` makeAddrRange local bits
          sameNetwork _ = False
          hop = gateway <|> nextHop
          -- A point-to-point modem can have a default route with no gateway.
          onLink = hop == Nothing && device.usesARP && any sameNetwork device.assigned
      if kind == #{const RTN_UNICAST}
        then Just (Transport index source hop onLink (maybe device.mtu (min device.mtu) mtu))
        else Nothing
  pure (listToMaybe (catMaybes found))
