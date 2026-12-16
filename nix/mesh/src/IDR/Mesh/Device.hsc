-- The WireGuard interface of a workload, read from the kernel. Never keep
-- the private key of the device dump. A peer spanning several messages
-- repeats its public key and continues its allowed IPs.
module IDR.Mesh.Device (Device (..), Peer (..), readDevice, present, inspect) where

#include <linux/wireguard.h>
#include <sys/socket.h>

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Monad (mfilter, unless)
import Data.Binary.Get (getInt64host, getWord16host, getWord8, skip)
import Data.ByteString qualified as BS
import Data.IP (IP)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import IDR.Mesh.Namespace qualified as NS
import IDR.Netlink
import System.IO.Error (catchIOError)

data Device = Device {publicKey :: BS.ByteString, listenPort :: Int, peers :: M.Map BS.ByteString Peer}

-- The endpoint is where the peer's packets go now. The handshake is in
-- seconds since the epoch, and 0 if there was none.
data Peer = Peer {presharedKey :: Maybe BS.ByteString, allowedIPs :: [(IP, Int)], endpoint :: Maybe IP, handshake :: Integer}

instance Semigroup Peer where
  Peer k as e h <> Peer k' as' e' h' = Peer (k <|> k') (as <> as') (e <|> e') (max h h')

-- Whether the namespace has an idr-mesh interface, of any kind.
present :: NS.Handle -> IO Bool
present pin = inspect . withRouteIn (NS.path pin) $ \s -> isJust <$> interfaceIndex s "idr-mesh"

-- Reads a namespace's network state. A dump fails when the state changes
-- meanwhile, as while another plugin sets up the same namespace.
inspect :: IO a -> IO a
inspect action = attempt (5 :: Int)
 where
  attempt n = action `catchIOError` \e ->
    if n > 1 then threadDelay 20000 >> attempt (n - 1) else ioError e

readDevice :: NS.Workload -> IO Device
readDevice ns = inspect $ do
  parts <- wireGuardDeviceIn (NS.path (NS.Pinned ns)) "idr-mesh" $ do
    attrs <- attributes
    port <- readAttr getWord16host #{const WGDEVICE_A_LISTEN_PORT} attrs
    entries <- fromMaybe [] <$> readAttr attributeList #{const WGDEVICE_A_PEERS} attrs
    (,,) (M.lookup #{const WGDEVICE_A_PUBLIC_KEY} attrs >>= key) port <$> mapM peer entries
  let first field = maybe (fail "Incomplete WireGuard device") pure (listToMaybe (mapMaybe field parts))
  Device <$> first (\(k, _, _) -> k) <*> first (\(_, p, _) -> fromIntegral <$> p) <*> pure (M.fromListWith (flip (<>)) (concat [ps | (_, _, ps) <- parts]))
 where
  -- The kernel sends an unset key as zeros.
  key bytes = BS.copy <$> mfilter (BS.any (/= 0)) (Just bytes)
  peer (_, bytes) = do
    -- The nested peer record has its own attribute stream.
    attrs <- decode attributes bytes
    public <- maybe (fail "Missing peer public key") pure (M.lookup #{const WGPEER_A_PUBLIC_KEY} attrs)
    unless (BS.length public == 32) (fail "Invalid peer public key")
    stamp <- readAttr (getInt64host <* skip 8) #{const WGPEER_A_LAST_HANDSHAKE_TIME} attrs
    ranges <- fromMaybe [] <$> readAttr attributeList #{const WGPEER_A_ALLOWEDIPS} attrs
    allowed <- mapM (range . snd) ranges
    to <- traverse (decode socketAddress) (M.lookup #{const WGPEER_A_ENDPOINT} attrs)
    pure (BS.copy public, Peer (M.lookup #{const WGPEER_A_PRESHARED_KEY} attrs >>= key) allowed (to >>= id) (fromIntegral (fromMaybe 0 stamp)))
  -- A sockaddr_in or sockaddr_in6, whose address follows the port, and in
  -- IPv6 also the flow label.
  socketAddress = do
    family <- getWord16host
    skip 2
    case family of
      #{const AF_INET} -> Just <$> address #{const AF_INET}
      #{const AF_INET6} -> skip 4 >> Just <$> address #{const AF_INET6}
      _ -> pure Nothing
  range bytes = do
    attrs <- decode attributes bytes
    family <- readAttr getWord16host #{const WGALLOWEDIP_A_FAMILY} attrs
    ip <- traverse (\af -> readAttr (address (fromIntegral af)) #{const WGALLOWEDIP_A_IPADDR} attrs) family
    bits <- readAttr getWord8 #{const WGALLOWEDIP_A_CIDR_MASK} attrs
    maybe (fail "Invalid WireGuard allowed IP") pure ((,) <$> (ip >>= id) <*> (fromIntegral <$> bits))
