-- The sockets of both protocols. Every datagram leaves with a hop limit of
-- 255, and a challenge or an answer counts only if it still has it: both
-- machines are then on the same link.
module IDR.LAN.Socket (
  mdnsPort,
  openMulticast,
  sendMulticast,
  openResponder,
  Packet (..),
  receiveAt,
  replyTo,
  withChallenger,
  receiveAnswer,
) where

#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>

import Control.Exception (bracket, bracketOnError)
import Control.Monad (void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.IP (IP (IPv4, IPv6), fromHostAddress, fromHostAddress6, fromIPv6b, fromSockAddr, toHostAddress, toHostAddress6)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Word (Word32, Word8)
import Foreign.C.Types (CChar, CInt)
import Foreign.Marshal.Array (pokeArray)
import Foreign.Ptr (castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import IDR.LAN.Interfaces (Family (..), familyOf)
import Network.Socket hiding (Family)
import Network.Socket.ByteString (recvMsg, sendMsg, sendTo)

mdnsPort :: PortNumber
mdnsPort = 5353

group :: Family -> IP
group V4 = IPv4 "224.0.0.251"
group V6 = IPv6 "ff02::fb"

-- The interface is the scope of a link-local address.
at :: IP -> PortNumber -> Int -> SockAddr
at (IPv4 a) port _ = SockAddrInet port (toHostAddress a)
at (IPv6 a) port index = SockAddrInet6 port 0 (toHostAddress6 a) (fromIntegral index)

open :: Family -> IO Socket
open family = bracketOnError create close $ \s -> do
  case family of
    V4 -> do
      set s #{const IPPROTO_IP} #{const IP_TTL} 255
      set s #{const IPPROTO_IP} #{const IP_MULTICAST_TTL} 255
      setSocketOption s RecvIPv4TTL 1
    V6 -> do
      setSocketOption s IPv6Only 1
      set s #{const IPPROTO_IPV6} #{const IPV6_UNICAST_HOPS} 255
      set s #{const IPPROTO_IPV6} #{const IPV6_MULTICAST_HOPS} 255
      setSocketOption s RecvIPv6HopLimit 1
  pure s
 where
  create = socket (case family of V4 -> AF_INET; V6 -> AF_INET6) Datagram defaultProtocol

set :: Socket -> CInt -> CInt -> CInt -> IO ()
set s level option = setSockOpt s (SockOpt level option)

-- What setsockopt copies, zeroed and then written by the action.
data Device = Device String

instance Storable Device where
  sizeOf _ = #{const IFNAMSIZ}
  alignment _ = 1
  peek _ = fail "write only"
  poke p (Device name) = pokeArray (castPtr p) (take #{const IFNAMSIZ} (map (fromIntegral . fromEnum) name ++ repeat (0 :: CChar)))

data Membership4 = Membership4 Word32 CInt

instance Storable Membership4 where
  sizeOf _ = #{size struct ip_mreqn}
  alignment _ = #{alignment struct ip_mreqn}
  peek _ = fail "write only"
  poke p (Membership4 address index) = do
    #{poke struct ip_mreqn, imr_multiaddr} p address
    #{poke struct ip_mreqn, imr_address} p (0 :: Word32)
    #{poke struct ip_mreqn, imr_ifindex} p index

data Membership6 = Membership6 [Word8] CInt

instance Storable Membership6 where
  sizeOf _ = #{size struct ipv6_mreq}
  alignment _ = #{alignment struct ipv6_mreq}
  peek _ = fail "write only"
  poke p (Membership6 address index) = do
    pokeArray (plusPtr p #{offset struct ipv6_mreq, ipv6mr_multiaddr}) address
    #{poke struct ipv6_mreq, ipv6mr_interface} p index

bindToDevice :: Socket -> String -> IO ()
bindToDevice s name = setSockOpt s (SockOpt #{const SOL_SOCKET} #{const SO_BINDTODEVICE}) (Device name)

-- Bound to the group instead of every address, the socket takes no unicast
-- traffic from another mDNS service on the machine.
openMulticast :: Int -> String -> Family -> IO Socket
openMulticast index name family = bracketOnError (open family) close $ \s -> do
  setSocketOption s ReuseAddr 1
  bindToDevice s name
  bind s (at (group family) mdnsPort index)
  case group family of
    IPv4 a -> setSockOpt s (SockOpt #{const IPPROTO_IP} #{const IP_ADD_MEMBERSHIP}) (Membership4 (toHostAddress a) (fromIntegral index))
    IPv6 a -> setSockOpt s (SockOpt #{const IPPROTO_IPV6} #{const IPV6_JOIN_GROUP}) (Membership6 (map fromIntegral (fromIPv6b a)) (fromIntegral index))
  pure s

sendMulticast :: Int -> Family -> Socket -> ByteString -> IO ()
sendMulticast index family s bytes = void (sendTo s bytes (at (group family) mdnsPort index))

openResponder :: PortNumber -> Family -> IO Socket
openResponder port family = bracketOnError (open family) close $ \s -> do
  case family of
    V4 -> setSocketOption s RecvIPv4PktInfo 1
    V6 -> setSocketOption s RecvIPv6PktInfo 1
  bind s $ case family of
    V4 -> SockAddrInet port 0
    V6 -> SockAddrInet6 port 0 (0, 0, 0, 0) 0
  pure s

data Packet = Packet
  { peer :: SockAddr,
    source :: IP,
    destination :: IP,
    interface :: Int,
    payload :: ByteString
  }

-- Nothing for a datagram that crossed a router.
receiveAt :: Socket -> IO (Maybe Packet)
receiveAt s = do
  (peer, payload, control, _) <- recvMsg s 512 256 mempty
  pure $ do
    True <- Just (unrouted control)
    (source, _) <- fromSockAddr peer
    (interface, destination) <- listToMaybe (mapMaybe v4 control ++ mapMaybe v6 control)
    pure Packet {peer, source, destination, interface, payload}
 where
  -- network 3.2.9 reads the 32-bit index together with the field after it.
  v4 c = (\(IPv4PktInfo index _ a) -> (fromIntegral (fromIntegral index :: CInt), IPv4 (fromHostAddress a))) <$> decodeCmsg c
  v6 c = (\(IPv6PktInfo index a) -> (index, IPv6 (fromHostAddress6 a))) <$> decodeCmsg c

unrouted :: [Cmsg] -> Bool
unrouted control = elem 255 (mapMaybe v4 control ++ mapMaybe v6 control)
 where
  v4 c = (\(IPv4TTL n) -> fromIntegral n :: Int) <$> decodeCmsg c
  v6 c = (\(IPv6HopLimit n) -> fromIntegral n) <$> decodeCmsg c

-- Answers from the address and interface that the datagram arrived at.
replyTo :: Socket -> Packet -> ByteString -> IO ()
replyTo s to bytes = void (sendMsg s to.peer [bytes] [from] mempty)
 where
  from = case to.destination of
    IPv4 a -> encodeCmsg (IPv4PktInfo to.interface (toHostAddress a) 0)
    IPv6 a -> encodeCmsg (IPv6PktInfo to.interface (toHostAddress6 a))

-- A socket that exchanges datagrams with one address and port only.
withChallenger :: String -> IP -> PortNumber -> (Socket -> IO a) -> IO a
withChallenger name ip port use = bracket (open (familyOf ip)) close $ \s -> do
  bindToDevice s name
  connect s (at ip port 0)
  use s

receiveAnswer :: Socket -> IO (Maybe ByteString)
receiveAnswer s = do
  (_, payload, control, _) <- recvMsg s 512 256 mempty
  pure (if unrouted control && not (B.null payload) then Just payload else Nothing)
