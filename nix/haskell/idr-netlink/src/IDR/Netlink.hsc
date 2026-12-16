{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Linux netlink dumps. One socket per inspection, with no multicast
-- subscriptions. A partial dump must never be mistaken for absent devices.
module IDR.Netlink (
  inNamespace,
  socketIn,
  subscribe,
  subscribeIn,
  withRoute,
  withRouteIn,
  decode,
  dump,
  exchange,
  RouteLookup,
  withRouteLookups,
  attributes,
  attributeList,
  readAttr,
  number,
  string,
  address,
  AddressInfo (..),
  addresses,
  addressesOn,
  interfaceIndex,
  linkRows,
  linkRowsWithFlags,
  wireGuardDevice,
  updateWireGuard,
  wireGuardDeviceIn,
  Route (..),
  routes,
  routeTable,
  ipv4,
  ipv6,
) where

#include <sys/socket.h>
#include <linux/rtnetlink.h>
#include <linux/genetlink.h>
#include <linux/wireguard.h>
#include <linux/if_link.h>
#include <linux/if.h>
#include <linux/if_addr.h>
#include <linux/neighbour.h>

import Control.Concurrent.Async (wait, withAsyncBound)
import Control.Exception (bracket, bracketOnError)
import Control.Monad (forM_, unless, void, when)
import Data.Binary.Get
import Data.Binary.Put
import Data.Bits (testBit, (.&.), (.|.))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.IP (IP (IPv4, IPv6), toIPv4, toIPv6b)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.Word (Word16, Word32, Word8)
import Foreign.C.Error (throwErrnoIfMinus1_, throwErrnoPathIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.ForeignPtr (mallocForeignPtrBytes, withForeignPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Network.Socket (Socket, SocketType (Raw), close, socket)
import Network.Socket qualified as Socket
import Network.Socket.Address (SocketAddress (..), bind, recvBufFrom, recvFrom, sendTo)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd (..))
import System.Timeout (timeout)

foreign import ccall unsafe "idr_socket_in" openIn :: CString -> CInt -> CInt -> CInt -> IO CInt

-- Like Network.Socket.socket, in the network namespace that the path names.
-- The socket stays there, so its options, bind, connect and listen need no
-- thread in that namespace.
socketIn :: FilePath -> Socket.Family -> SocketType -> Socket.ProtocolNumber -> IO Socket
socketIn path family kind@(Socket.GeneralSocketType raw) protocol = bracketOnError opened close $ \s -> s <$ defaults s
  where
    opened = withCString path (\p -> throwErrnoPathIfMinus1 "open socket in" path (openIn p (Socket.packFamily family) raw protocol)) >>= Socket.mkSocket
    -- The defaults of Network.Socket.socket.
    defaults s = do
      when (family == Socket.AF_INET6 && kind `elem` [Socket.Stream, Socket.Datagram]) $ Socket.setSocketOption s Socket.IPv6Only 0
      when (family == Socket.AF_INET) $ Socket.setSocketOption s Socket.DontFragment 1

foreign import ccall unsafe "setns" enterNetwork :: CInt -> CInt -> IO CInt

-- Only a fresh bound OS thread enters the namespace. It exits there. An OS
-- thread that the runtime starts from it meanwhile stays in the namespace,
-- so prefer a socket that socketIn opens there.
inNamespace :: FilePath -> IO a -> IO a
inNamespace path action = withAsyncBound run wait
 where
  run = bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \(Fd fd) -> do
    throwErrnoIfMinus1_ "setns(network)" (enterNetwork fd 0x40000000)
    action

data Endpoint = Endpoint Word32 Word32

instance SocketAddress Endpoint where
  sizeOfSocketAddress _ = #{size struct sockaddr_nl}
  peekSocketAddress p = Endpoint <$> peekByteOff p #{offset struct sockaddr_nl, nl_pid} <*> peekByteOff p #{offset struct sockaddr_nl, nl_groups}
  pokeSocketAddress p (Endpoint port groups) = do
    pokeByteOff p 0 (#{const AF_NETLINK} :: Word16)
    pokeByteOff p 2 (0 :: Word16)
    pokeByteOff p #{offset struct sockaddr_nl, nl_pid} port
    pokeByteOff p #{offset struct sockaddr_nl, nl_groups} groups

subscribe :: CInt -> Word32 -> IO Socket
subscribe protocol = joined (socket Socket.AF_ROUTE Raw protocol)

-- In the network namespace that the path names.
subscribeIn :: FilePath -> CInt -> Word32 -> IO Socket
subscribeIn path protocol = joined (socketIn path Socket.AF_ROUTE Raw protocol)

joined :: IO Socket -> Word32 -> IO Socket
joined open groups = bracketOnError open close $ \s -> s <$ bind s (Endpoint 0 groups)

withRoute :: (Socket -> IO a) -> IO a
withRoute = bracket (subscribe 0 0) close

withRouteIn :: FilePath -> (Socket -> IO a) -> IO a
withRouteIn path = bracket (subscribeIn path 0 0) close

decode :: (MonadFail m) => Get a -> BS.ByteString -> m a
decode parser bytes = case runGetOrFail parser (BL.fromStrict bytes) of
  Left (_, _, err) -> fail ("netlink: " ++ err)
  Right (_, _, result) -> pure result

align :: Int -> Get ()
align n = skip (mod (-n) 4)

dump :: Socket -> Word16 -> Word16 -> Word8 -> Get a -> IO [a]
dump s request reply af = exchange s request reply True (BS.pack [af, 0, 0, 0])

exchange :: Socket -> Word16 -> Word16 -> Bool -> BS.ByteString -> Get a -> IO [a]
exchange s request reply multipart = exchangeWith s (recvFrom s datagramSize) request reply (if multipart then #{const NLM_F_DUMP} else 0)

datagramSize :: Int
datagramSize = 65536

type RouteLookup a = BS.ByteString -> Get a -> IO [a]

-- Reuse one receive buffer for sequential lookups. A fresh 64 KiB
-- buffer per endpoint allocates 256 MiB per scan of 4096 peers.
withRouteLookups :: (RouteLookup a -> IO b) -> IO b
withRouteLookups use = withRoute $ \s -> do
  buffer <- mallocForeignPtrBytes datagramSize
  let receive = withForeignPtr buffer $ \ptr -> do
        (n, sender) <- recvBufFrom s ptr datagramSize
        (,sender) <$> BS.packCStringLen (ptr, n)
  use (exchangeWith s receive #{const RTM_GETROUTE} #{const RTM_NEWROUTE} 0)

exchangeWith :: Socket -> IO (BS.ByteString, Endpoint) -> Word16 -> Word16 -> Word16 -> BS.ByteString -> Get a -> IO [a]
exchangeWith s readDatagram request reply mode payload parse = do
  let packet = BL.toStrict . runPut $ do
        putWord32host (fromIntegral (16 + BS.length payload))
        putWord16host request
        putWord16host (#{const NLM_F_REQUEST} .|. mode)
        putWord32host 1
        putWord32host 0
        putByteString payload
  sent <- sendTo s packet (Endpoint 0 0)
  unless (sent == BS.length packet) (fail "Short netlink request")
  timeout 5000000 (receive []) >>= maybe (fail "Timed out reading netlink dump") pure
 where
  multipart = mode == #{const NLM_F_DUMP}
  receive chunks = do
    (bytes, Endpoint sender groups) <- readDatagram
    unless
      (sender == 0 && groups == 0 && not (BS.null bytes) && BS.length bytes < datagramSize)
      (fail "Invalid netlink sender or datagram size")
    (rows, done) <- decode messages bytes
    if done || not multipart then pure (concat (reverse (rows : chunks))) else receive (rows : chunks)
  messages = do
    n <- fromIntegral <$> getWord32host
    kind <- getWord16host
    flags <- getWord16host
    seqno <- getWord32host
    skip 4
    unless
      (n >= 16 && n <= datagramSize && seqno == 1 && flags .&. #{const NLM_F_DUMP_INTR} == 0)
      (fail "Interrupted or malformed dump")
    if kind == #{const NLMSG_DONE}
      then do
        status <- getInt32host
        unless (status == 0) (fail ("Dump failed: " ++ show status))
        pure ([], True)
      else do
        unless (kind == reply) (fail ("Unexpected reply " ++ show kind))
        row <- isolate (n - 16) parse
        align n
        end <- isEmpty
        (rest, done) <- if end then pure ([], False) else messages
        pure (row : rest, done)

type Attributes = Map Word16 BS.ByteString

attributes :: Get Attributes
attributes = M.fromList <$> attributeList

-- Nested arrays such as WireGuard peers repeat the same attribute ID.
attributeList :: Get [(Word16, BS.ByteString)]
attributeList = go []
 where
  go acc = do
    end <- isEmpty
    if end
      then pure (reverse acc)
      else do
        n <- fromIntegral <$> getWord16host
        key <- getWord16host
        when (n < 4) (fail "Invalid attribute length")
        bytes <- getByteString (n - 4)
        align n
        go ((key .&. 0x3fff, bytes) : acc)

readAttr :: Get a -> Word16 -> Attributes -> Get (Maybe a)
readAttr parser key attrs = traverse parse (M.lookup key attrs)
 where
  parse bytes = case runGetOrFail parser (BL.fromStrict bytes) of
    Right (rest, _, v) | BL.null rest -> pure v
    _ -> fail ("Invalid attribute " ++ show key)

number :: Word16 -> Attributes -> Get (Maybe Int)
number = readAttr (fromIntegral <$> getWord32host)

string :: Word16 -> Attributes -> String
string key = maybe "" (B.unpack . B.takeWhile (/= '\0')) . M.lookup key

address :: Word8 -> Get IP
address af
  | af == #{const AF_INET} = IPv4 . toIPv4 . map fromIntegral . BS.unpack <$> getByteString 4
  | af == #{const AF_INET6} = IPv6 . toIPv6b . map fromIntegral . BS.unpack <$> getByteString 16
  | otherwise = fail "Unsupported address family"

ipv4, ipv6 :: Word8
ipv4 = #{const AF_INET}
ipv6 = #{const AF_INET6}

data AddressInfo = AddressInfo
  { interface :: Int,
    local :: IP,
    prefixLength :: Int,
    global :: Bool,
    tentative :: Bool,
    dadFailed :: Bool,
    deprecated :: Bool,
    protocol :: Maybe Word8
  }

addresses :: Socket -> IO [AddressInfo]
addresses s = catMaybes <$> dump s #{const RTM_GETADDR} #{const RTM_NEWADDR} 0 entry
 where
  entry = do
    af <- getWord8
    bits <- fromIntegral <$> getWord8
    flags <- getWord8
    scope <- getWord8
    index <- fromIntegral <$> getWord32host
    attrs <- attributes
    if af /= ipv4 && af /= ipv6
      then pure Nothing
      else do
        ext <- fromMaybe (fromIntegral flags) <$> number #{const IFA_FLAGS} attrs
        proto <- readAttr getWord8 #{const IFA_PROTO} attrs
        let key = if M.member #{const IFA_LOCAL} attrs then #{const IFA_LOCAL} else #{const IFA_ADDRESS}
        ip <- readAttr (address af) key attrs
        pure $
          ( \a ->
              AddressInfo
                index
                a
                bits
                (scope == #{const RT_SCOPE_UNIVERSE})
                (ext .&. #{const IFA_F_TENTATIVE} /= 0)
                (ext .&. #{const IFA_F_DADFAILED} /= 0)
                (ext .&. #{const IFA_F_DEPRECATED} /= 0)
                proto
          )
            <$> ip

addressesOn :: String -> IO [AddressInfo]
addressesOn name =
  Socket.ifNameToIndex name >>= \case
    Nothing -> pure []
    Just index -> filter (\a -> a.interface == index) <$> withRoute addresses

-- For a socket in another namespace. A lookup of a missing name would make
-- the kernel start modprobe.
interfaceIndex :: Socket -> String -> IO (Maybe Int)
interfaceIndex s name = lookup name <$> linkRows s (\index _ attrs -> pure (string #{const IFLA_IFNAME} attrs, index))

linkRows :: Socket -> (Int -> Bool -> Attributes -> Get a) -> IO [a]
linkRows s parse = linkRowsWithFlags s $ \index flags -> parse index (flags .&. #{const IFF_UP} /= 0)

linkRowsWithFlags :: Socket -> (Int -> Word32 -> Attributes -> Get a) -> IO [a]
linkRowsWithFlags s parse = dump s #{const RTM_GETLINK} #{const RTM_NEWLINK} 0 $ do
  skip 4
  index <- fromIntegral <$> getWord32host
  flags <- getWord32host
  skip 4
  attributes >>= parse index flags

genericRequest :: Word8 -> Word8 -> Word16 -> String -> BS.ByteString
genericRequest cmd version key name = BL.toStrict . runPut $ genericName cmd version key name

genericName :: Word8 -> Word8 -> Word16 -> String -> Put
genericName cmd version key name = do
  putWord8 cmd
  putWord8 version
  putWord16host 0
  let size = length name + 5
  putWord16host (fromIntegral size)
  putWord16host key
  putByteString (B.pack name)
  putByteString (BS.replicate (1 + mod (-size) 4) 0)

-- The kernel may split a single peer across several dump messages. Let each
-- reader decode just the public fields it needs before leaving the namespace.
wireGuardDevice :: String -> Get a -> IO [a]
wireGuardDevice = wireGuardDump (subscribe #{const NETLINK_GENERIC} 0)

-- In the network namespace that the path names.
wireGuardDeviceIn :: FilePath -> String -> Get a -> IO [a]
wireGuardDeviceIn path = wireGuardDump (subscribeIn path #{const NETLINK_GENERIC} 0)

wireGuardDump :: IO Socket -> String -> Get a -> IO [a]
wireGuardDump open interface parse =
  withWireGuardOn open $ \s family -> do
    let device = genericRequest #{const WG_CMD_GET_DEVICE} #{const WG_GENL_VERSION} #{const WGDEVICE_A_IFNAME} interface
    exchange s family family True device (skip 4 >> parse)

withWireGuard :: (Socket -> Word16 -> IO a) -> IO a
withWireGuard = withWireGuardOn (subscribe #{const NETLINK_GENERIC} 0)

withWireGuardOn :: IO Socket -> (Socket -> Word16 -> IO a) -> IO a
withWireGuardOn open use =
  bracket open close $ \s -> do
    let lookupFamily = genericRequest #{const CTRL_CMD_GETFAMILY} 1 #{const CTRL_ATTR_FAMILY_NAME} #{const_str WG_GENL_NAME}
    [Just family] <-
      exchange s #{const GENL_ID_CTRL} #{const GENL_ID_CTRL} False lookupFamily $
        skip 4 >> attributes >>= readAttr getWord16host #{const CTRL_ATTR_FAMILY_ID}
    use s family

-- Each payload holds the attributes that follow the interface name in one
-- request. The kernel applies a request under the device's lock and
-- acknowledges it once every peer in it has changed.
updateWireGuard :: String -> [Put] -> IO ()
updateWireGuard interface payloads =
  withWireGuard $ \s family -> forM_ payloads $ \payload -> do
    let request = BL.toStrict . runPut $ do
          genericName #{const WG_CMD_SET_DEVICE} #{const WG_GENL_VERSION} #{const WGDEVICE_A_IFNAME} interface
          payload
    exchangeWith s (recvFrom s datagramSize) family #{const NLMSG_ERROR} #{const NLM_F_ACK} request $ do
      status <- getInt32host
      unless (status == 0) (fail ("WireGuard update failed: " ++ show status))
      void getRemainingLazyByteString

data Route = Route
  { table :: Int,
    output :: Maybe Int,
    destination :: Maybe IP,
    prefixLength :: Int,
    preferredSource :: Maybe IP,
    gateway :: Maybe IP,
    metric :: Maybe Int,
    protocol :: Int,
    mtu :: Maybe Int,
    mtuLocked :: Bool,
    direct :: Bool,
    unicast :: Bool
  }

routes :: Socket -> Word8 -> Int -> IO [Route]
routes s familyNumber protocolTag = routeTable s familyNumber (== protocolTag)

routeTable :: Socket -> Word8 -> (Int -> Bool) -> IO [Route]
routeTable s familyNumber include = catMaybes <$> dump s #{const RTM_GETROUTE} #{const RTM_NEWROUTE} familyNumber route
 where
  route = do
    af <- getWord8
    bits <- fromIntegral <$> getWord8
    from <- getWord8
    tos <- getWord8
    table <- getWord8
    proto <- getWord8
    skip 1
    kind <- getWord8
    flags <- getWord32host
    attrs <- attributes
    if af /= familyNumber || not (include (fromIntegral proto)) || flags .&. #{const RTM_F_CLONED} /= 0
      then pure Nothing
      else do
        via <- number #{const RTA_OIF} attrs
        tid <- fromMaybe (fromIntegral table) <$> number #{const RTA_TABLE} attrs
        dst <- readAttr (address af) #{const RTA_DST} attrs
        src <- readAttr (address af) #{const RTA_PREFSRC} attrs
        gw <- readAttr (address af) #{const RTA_GATEWAY} attrs
        metric <- number #{const RTA_PRIORITY} attrs
        metrics <- fromMaybe M.empty <$> readAttr attributes #{const RTA_METRICS} attrs
        mtu <- number #{const RTAX_MTU} metrics
        locks <- fromMaybe 0 <$> number #{const RTAX_LOCK} metrics
        let mtuLocked = testBit locks #{const RTAX_MTU}
            direct = from == 0 && tos == 0 && all (`M.notMember` attrs)
              [#{const RTA_GATEWAY}, #{const RTA_VIA}, #{const RTA_MULTIPATH}, #{const RTA_NH_ID}, #{const RTA_ENCAP}]
        pure (Just (Route tid via dst bits src gw metric (fromIntegral proto) mtu mtuLocked direct (kind == #{const RTN_UNICAST})))
