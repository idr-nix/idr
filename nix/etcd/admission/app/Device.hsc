-- The WireGuard interfaces of the network namespace that the program runs in.
-- Secrets reach wg on its standard input, and wg's messages, which can quote
-- them, are not repeated.
module Device
  ( Device (..),
    Peer (..),
    Handshake,
    readDevice,
    exists,
    setPrivateKey,
    listenOn,
    Change (..),
    install,
    remove,
    assign,
  )
where

#include <linux/wireguard.h>

import Control.Exception (catch)
import Control.Monad (forM_, unless, void)
import Crypto.Error (CryptoFailable (..))
import Crypto.PubKey.Curve25519 (secretKey)
import Data.Binary.Get
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as B
import Data.IP (IP (..), IPv6)
import Data.Int (Int64)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word16)
import GHC.IO.Exception (IOException)
import IDR.Common.Process (callChild, filterBytes)
import IDR.Netlink qualified as NL
import Network.Socket (ifNameToIndex)
import Protocol (Bytes32, base64, bytes32)
import System.Exit (ExitCode (..))

type Handshake = (Int64, Int64)

data Peer = Peer
  { presharedKey :: ByteString,
    allowed :: [(IP, Int)],
    -- Nothing before the first one.
    handshake :: Maybe Handshake
  }

data Device = Device
  { privateKey :: Maybe ByteString,
    listenPort :: Int,
    peers :: Map Bytes32 Peer
  }

exists :: String -> IO Bool
exists name = isJust <$> ifNameToIndex name

-- The kernel can spread one peer over several messages, which repeat its key.
-- A dump that a change interrupted is read again.
readDevice :: String -> IO Device
readDevice name = attempt `catch` \e -> const attempt (e :: IOException)
  where
    attempt = do
      parts <- NL.wireGuardDevice name $ do
        attrs <- NL.attributes
        port <- NL.readAttr getWord16host #{const WGDEVICE_A_LISTEN_PORT} attrs
        entries <- fromMaybe [] <$> NL.readAttr NL.attributeList #{const WGDEVICE_A_PEERS} attrs
        rows <- mapM (peer . snd) entries
        pure (Map.lookup #{const WGDEVICE_A_PRIVATE_KEY} attrs, port, rows)
      case parts of
        (key, Just port, _) : _ ->
          pure (Device (BS.copy <$> key) (fromIntegral port) (Map.fromListWith join (concat [rows | (_, _, rows) <- parts])))
        _ -> fail ("Cannot read WireGuard interface " ++ name)
    join later first = first {allowed = first.allowed ++ later.allowed}
    peer bytes = do
      attrs <- NL.decode NL.attributes bytes
      key <- maybe (fail "Invalid WireGuard peer") pure (Map.lookup #{const WGPEER_A_PUBLIC_KEY} attrs >>= bytes32)
      let psk = maybe BS.empty BS.copy (Map.lookup #{const WGPEER_A_PRESHARED_KEY} attrs)
      stamp <- NL.readAttr ((,) <$> getInt64host <*> getInt64host) #{const WGPEER_A_LAST_HANDSHAKE_TIME} attrs
      ranges <- fromMaybe [] <$> NL.readAttr NL.attributeList #{const WGPEER_A_ALLOWEDIPS} attrs
      addresses <- mapM (range . snd) ranges
      pure (key, Peer psk addresses (if stamp == Just (0, 0) then Nothing else stamp))
    range bytes = do
      attrs <- NL.decode NL.attributes bytes
      family <- fromMaybe 0 <$> NL.readAttr getWord16host #{const WGALLOWEDIP_A_FAMILY} attrs
      bits <- NL.readAttr getWord8 #{const WGALLOWEDIP_A_CIDR_MASK} attrs
      ip <- NL.readAttr (NL.address (fromIntegral (family :: Word16))) #{const WGALLOWEDIP_A_IPADDR} attrs
      maybe (fail "Invalid WireGuard address") pure ((,) <$> ip <*> (fromIntegral <$> bits))

wg :: [String] -> ByteString -> IO ()
wg args input = do
  (status, _, _) <- filterBytes "wg" args input
  unless (status == ExitSuccess) $ fail ("wg " ++ unwords (take 2 args) ++ " failed (" ++ show status ++ ")")

setPrivateKey :: String -> ByteString -> IO ()
setPrivateKey name key = case secretKey key of
  CryptoPassed valid -> wg ["set", name, "private-key", "/dev/stdin"] (B64.encode (convert valid) <> "\n")
  CryptoFailed _ -> fail "Invalid WireGuard private key"

listenOn :: String -> Int -> IO ()
listenOn name port = wg ["set", name, "listen-port", show port] ""

data Change = Change
  { key :: Bytes32,
    psk :: ByteString,
    address :: IPv6,
    -- Extra lines for a client, whose peer is the server.
    dial :: Maybe ByteString
  }

install :: String -> Change -> IO ()
install name change =
  wg ["addconf", name, "/dev/stdin"] . B.unlines $
    [ "[Peer]",
      "PublicKey = " <> base64 change.key,
      "PresharedKey = " <> B64.encode change.psk,
      "AllowedIPs = " <> B.pack (show change.address) <> "/128"
    ]
      ++ foldMap (\endpoint -> ["Endpoint = " <> endpoint, "PersistentKeepalive = 25"]) change.dial

remove :: String -> [Bytes32] -> IO ()
remove _ [] = pure ()
remove name keys = wg (["set", name] ++ concat [["peer", B.unpack (base64 key), "remove"] | key <- keys]) ""

-- Leaves the address as the only one of its interface, which is then up. Its
-- /64 routes the peers.
assign :: String -> IPv6 -> IO ()
assign name address = do
  let change op ip bits = callChild "ip" ["-6", "address", op, show ip ++ "/" ++ show bits, "dev", name, "nodad"]
  present <- NL.addressesOn name
  let held = [(a.local, a.prefixLength) | a <- present, a.global]
  unless ((IPv6 address, 64) `elem` held) $ change "replace" (IPv6 address) (64 :: Int)
  forM_ (nub held) $ \(ip, bits) ->
    unless (ip == IPv6 address) $ void (callChild "ip" ["-6", "address", "del", show ip ++ "/" ++ show bits, "dev", name])
  callChild "ip" ["link", "set", "dev", name, "up"]
