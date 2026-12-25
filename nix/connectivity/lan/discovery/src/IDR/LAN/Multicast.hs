-- One mDNS socket per uplink and address family, following the uplinks.
module IDR.LAN.Multicast
  ( Link (..),
    Links,
    maintain,
    multicast,
    Offer (..),
    enquiry,
    advertisement,
    asked,
    offers,
  )
where

import Control.Concurrent.Async (Async, async, cancel)
import Control.Concurrent.Async qualified as Async
import Control.Concurrent.STM (TVar, atomically, check, orElse, readTVar, readTVarIO, registerDelay, writeTVar)
import Control.Exception (finally)
import Control.Monad (forM_, forever, unless, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.Char (toLower)
import Data.Either (partitionEithers)
import Data.IP (IP (IPv4, IPv6), fromSockAddr)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import IDR.Common.Log (describe, logLine, trySync)
import IDR.LAN.Interfaces (Family, Interface (..))
import IDR.LAN.Socket (mdnsPort, openMulticast, sendMulticast)
import Network.DNS (DNSFlags (..), DNSHeader (..), DNSMessage (..), EDNSheader (NoEDNS), QorR (QR_Query), Question (..), RData (..), ResourceRecord (..), TYPE (A, AAAA, SRV), decode, defaultQuery, defaultResponse, encode)
import Network.Socket (PortNumber, SockAddr, Socket, close)
import Network.Socket.ByteString (recvFrom)

data Link = Link
  { interface :: Interface,
    sockets :: Map Family Socket
  }
  deriving (Eq)

type Links = Map Int Link

type Listener = (Socket, Async ())

-- Publishes an uplink together with its open sockets, so that whoever waits
-- for a change can send at once.
maintain :: TVar (Map Int Interface) -> TVar Links -> (Int -> SockAddr -> ByteString -> IO ()) -> IO ()
maintain wanted links receive = go Map.empty Map.empty
  where
    go :: Map Int Interface -> Map (Int, String, Family) Listener -> IO ()
    go seen listeners = do
      interfaces <- readTVarIO wanted
      let keys = Set.fromList [(index, i.name, family) | (index, i) <- Map.toList interfaces, family <- Set.toList i.families]
          (kept, stale) = Map.partitionWithKey (\key _ -> Set.member key keys) listeners
      forM_ stale $ \(s, listener) -> cancel listener `finally` close s
      (failed, opened) <- partitionEithers <$> mapM start (Set.toList (keys Set.\\ Map.keysSet kept))
      let current = Map.union kept (Map.fromList opened)
          link index i = Link i (Map.fromList [(family, s) | ((j, _, family), (s, _)) <- Map.toList current, j == index])
      unless (null failed && null opened && null stale && interfaces == seen) $
        atomically (writeTVar links (Map.mapWithKey link interfaces))
      retry <- if null failed then pure (check False) else (\due -> readTVar due >>= check) <$> registerDelay 5000000
      atomically $ (readTVar wanted >>= check . (/= interfaces)) `orElse` retry
      go interfaces current
    start key@(index, name, family) = do
      result <- trySync (openMulticast index name family)
      case result of
        Left problem -> do
          logLine ("Cannot use mDNS on " ++ name ++ " (" ++ show family ++ "): " ++ describe problem)
          pure (Left ())
        Right s -> do
          listener <- async (listen index s)
          Async.link listener
          pure (Right (key, (s, listener)))
    listen index s = forever $ do
      received <- trySync (recvFrom s 9000)
      case received of
        Right (bytes, from) -> receive index from bytes
        -- The interface went away or lost its address; netlink tells.
        Left _ -> void (registerDelay 1000000 >>= \due -> atomically (readTVar due >>= check))

-- An uplink can lose the address to send from at any moment.
multicast :: Int -> Link -> ByteString -> IO ()
multicast index link bytes = forM_ (Map.toList link.sockets) $ \(family, s) ->
  void (trySync (sendMulticast index family s bytes))

service, host :: ByteString -> ByteString
service ident = ident <> "._idr-lan._udp.local."
host ident = ident <> ".local."

-- Only another mDNS service sends from this port.
message :: SockAddr -> ByteString -> Maybe DNSMessage
message from bytes = case fromSockAddr from of
  Just (_, source) | source == mdnsPort -> either (const Nothing) Just (decode bytes)
  _ -> Nothing

enquiry :: [ByteString] -> ByteString
enquiry idents =
  encode
    defaultQuery
      { header = defaultQuery.header {flags = defaultQuery.header.flags {recDesired = False}},
        ednsHeader = NoEDNS,
        question = [Question (service ident) SRV | ident <- idents]
      }

advertisement :: [ByteString] -> PortNumber -> [IP] -> ByteString
advertisement idents port ips =
  encode
    defaultResponse
      { header = defaultResponse.header {flags = defaultResponse.header.flags {recDesired = False, recAvailable = False}},
        answer = [record (service ident) SRV (RD_SRV 0 0 (fromIntegral port) (host ident)) | ident <- idents],
        additional = [address (host ident) ip | ident <- idents, ip <- ips]
      }
  where
    -- The class IN with mDNS's bit to replace what is cached.
    record name kind = ResourceRecord name kind 0x8001 120
    address name (IPv4 a) = record name A (RD_A a)
    address name (IPv6 a) = record name AAAA (RD_AAAA a)

-- Whether a query asks for one of these IDs.
asked :: [ByteString] -> SockAddr -> ByteString -> Bool
asked idents from bytes = case message from bytes of
  Just m | m.header.flags.qOrR == QR_Query -> any wanted m.question
  _ -> False
  where
    names = map service idents
    wanted q = q.qtype == SRV && elem (B.map toLower q.qname) names

data Offer = Offer {ident :: ByteString, port :: PortNumber, ip :: IP} deriving (Eq, Ord)

-- What a response offers for these IDs, unverified.
offers :: [ByteString] -> SockAddr -> ByteString -> [Offer]
offers idents from bytes = case message from bytes of
  Just m
    | m.header.flags.qOrR /= QR_Query ->
        let records = m.answer ++ m.additional
         in [ Offer ident (fromIntegral port) ip
            | ident <- idents,
              r <- take 1 [r | r <- records, B.map toLower r.rrname == service ident, r.rrtype == SRV],
              RD_SRV _ _ port target <- [r.rdata],
              port /= 0,
              ip <- take 8 [ip | a <- records, a.rrname == target, Just ip <- [addressOf a.rdata]]
            ]
  _ -> []
  where
    addressOf (RD_A a) = Just (IPv4 a)
    addressOf (RD_AAAA a) = Just (IPv6 a)
    addressOf _ = Nothing
