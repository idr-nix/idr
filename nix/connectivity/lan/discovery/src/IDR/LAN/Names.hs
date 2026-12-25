-- Answers <label>.lan.idr from the published addresses. The machine's
-- resolvers send the zone here and nowhere else, so its names never leave
-- the machine.
module IDR.LAN.Names (serve) where

import Control.Concurrent.STM (TVar, readTVarIO)
import Control.Monad (forM_, forever, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.Char (toLower)
import Data.IP (IP (IPv4, IPv6))
import Data.Map.Strict qualified as Map
import IDR.Common.Log (trySync)
import IDR.LAN.Lookup (Published)
import Network.DNS hiding (sendTo)
import Network.Socket (Socket)
import Network.Socket.ByteString (recvFrom, sendTo)

serve :: TVar Published -> Socket -> IO ()
serve published s = forever . trySync $ do
  (bytes, from) <- recvFrom s 4096
  peers <- readTVarIO published
  forM_ (either (const Nothing) (answerTo peers) (decode bytes)) $ \m ->
    void (sendTo s (encode m) from)

zone :: ByteString
zone = "lan.idr."

answerTo :: Published -> DNSMessage -> Maybe DNSMessage
answerTo peers query
  | query.header.flags.qOrR == QR_Response = Nothing
  | otherwise = Just $ case query.question of
      [q] | query.header.flags.opcode == OP_STD -> look (B.map toLower q.qname) q
      _ -> reply NotImpl [] []
  where
    look name q
      | name == zone = reply NoErr [soa | q.qtype == SOA] [soa | q.qtype /= SOA]
      | Just label <- B.stripSuffix ("." <> zone) name =
          case Map.lookup (B.unpack label) peers of
            Nothing -> reply NameErr [] [soa]
            Just ips ->
              let found = [record q.qname q.qtype r | ip <- ips, Just r <- [addressFor q.qtype ip]]
               in reply NoErr found [soa | null found]
      | otherwise = reply Refused [] []
    reply code answers authorities =
      defaultResponse
        { header =
            DNSHeader
              { identifier = query.header.identifier,
                flags = defaultResponse.header.flags {recDesired = query.header.flags.recDesired, rcode = code}
              },
          ednsHeader = case query.ednsHeader of
            EDNSheader _ -> EDNSheader defaultEDNS
            other -> other,
          question = query.question,
          answer = answers,
          authority = authorities
        }
    addressFor A (IPv4 a) = Just (RD_A a)
    addressFor AAAA (IPv6 a) = Just (RD_AAAA a)
    addressFor _ _ = Nothing
    -- An address can go at any moment, so nobody may keep an answer.
    record name kind = ResourceRecord name kind classIN 0
    soa = record zone SOA (RD_SOA zone "nobody.invalid." 1 60 60 60 0)
