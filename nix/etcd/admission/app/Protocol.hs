-- Registration over UDP, version 1. Every datagram has 192 bytes, so that no
-- answer is larger than what asked for it:
--
--   version, kind, body padded with zeros, HMAC-SHA256 over all before it
--
--   1 request    client  group, public key, client nonce
--   2 challenge  server  group, client nonce, cookie
--   3 proof      client  group, public key, client nonce, cookie
--   4 reply      server  group, client nonce, status
--
-- The group's preshared key authenticates all four, each kind with a subkey of
-- its own. The cookie shows that the client receives at its source address. The
-- server keeps nothing for it. WireGuard itself proves the private key.
module Protocol
  ( Bytes32,
    bytes32,
    raw,
    base64,
    parseBase64,
    GroupId,
    groupId,
    Credential,
    credential,
    tunnelKey,
    sameKey,
    clientAddress,
    datagramSize,
    -- Client
    request,
    challenged,
    proof,
    replied,
    Status (..),
    -- Server
    CookieKey,
    newCookieKey,
    Received (..),
    receive,
    Proven (group, current, shared, key),
    conclude,
    cookieLifetime,
  )
where

import Control.Monad (guard)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.KDF.HKDF qualified as HKDF
import Crypto.MAC.HMAC (HMAC, hmac)
import Crypto.Random (getRandomBytes)
import Data.Binary.Get (getWord64be, runGet)
import Data.Binary.Put (Put, putByteString, putWord16be, putWord32be, putWord64be, runPut)
import Data.ByteArray (ScrubbedBytes, constEq, convert)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.IP (IPv6, fromIPv6b, toIPv6b)
import Data.List (find)
import MAlonzo.Code.Admission (fresh)
import Network.Socket (SockAddr (..))

newtype Bytes32 = Bytes32 ByteString deriving (Eq, Ord)

bytes32 :: ByteString -> Maybe Bytes32
bytes32 bytes = Bytes32 (BS.copy bytes) <$ guard (BS.length bytes == 32)

raw :: Bytes32 -> ByteString
raw (Bytes32 bytes) = bytes

base64 :: Bytes32 -> ByteString
base64 = B64.encode . raw

parseBase64 :: ByteString -> Maybe Bytes32
parseBase64 = either (const Nothing) bytes32 . B64.decode

newtype GroupId = GroupId ByteString deriving (Eq, Ord)

-- The names of the cluster, the member and the group.
groupId :: [ByteString] -> GroupId
groupId names = GroupId (BS.take 16 (digest (BS.concat ("idr-etcd-admission group 1" : map sized names))))
  where
    sized name = BL.toStrict (runPut (putWord32be (fromIntegral (BS.length name)) >> putByteString name))

digest :: ByteString -> ByteString
digest bytes = convert (hash bytes :: Digest SHA256)

data Kind = Request | Challenge | Proof | Reply deriving (Eq, Enum, Bounded)

data Credential = Credential {sealing :: Kind -> ScrubbedBytes, tunnel :: ScrubbedBytes}

credential :: GroupId -> Bytes32 -> ByteString -> Either String Credential
credential (GroupId group) server file
  | BS.length secret < 32 = Left "the preshared key has less than 32 characters"
  | otherwise = Right (Credential (\kind -> case kind of Request -> requests; Challenge -> challenges; Proof -> proofs; Reply -> replies) (derive "wireguard"))
  where
    secret = B.dropWhileEnd isSpace file
    root = HKDF.extract ("idr-etcd-admission 1" :: ByteString) secret :: HKDF.PRK SHA256
    derive label = HKDF.expand root (BS.concat [label, group, raw server]) 32 :: ScrubbedBytes
    requests = derive "request"
    challenges = derive "challenge"
    proofs = derive "proof"
    replies = derive "reply"

tunnelKey :: Credential -> ByteString
tunnelKey = convert . (.tunnel)

sameKey :: Credential -> ByteString -> Bool
sameKey c = constEq c.tunnel

-- The peer's address in the server's /64, which both ends derive.
clientAddress :: GroupId -> IPv6 -> Bytes32 -> IPv6
clientAddress (GroupId group) server key =
  toIPv6b (take 8 (fromIPv6b server) ++ map fromIntegral (BS.unpack (BS.take 8 host)))
  where
    host = digest (BS.concat ["idr-etcd-admission address 1", group, raw key])

datagramSize, macSize, headerSize :: Int
datagramSize = 192
macSize = 32
headerSize = 2

seal :: Kind -> Credential -> [ByteString] -> ByteString
seal kind c body = content <> authenticate (c.sealing kind) content
  where
    plain = BS.concat (BS.pack [1, number kind] : body)
    content = plain <> BS.replicate (datagramSize - macSize - BS.length plain) 0

number :: (Enum a, Num b) => a -> b
number kind = fromIntegral (fromEnum kind + 1)

authenticate :: ScrubbedBytes -> ByteString -> ByteString
authenticate key content = convert (hmac key content :: HMAC SHA256)

open :: Kind -> Credential -> ByteString -> Maybe ByteString
open kind c datagram = do
  let (content, mac) = BS.splitAt (datagramSize - macSize) datagram
  guard (BS.length datagram == datagramSize && BS.take headerSize content == BS.pack [1, number kind])
  guard (constEq (authenticate (c.sealing kind) content) mac)
  pure (BS.drop headerSize content)

-- The start of an answer's body, which only this group's request expects.
expected :: GroupId -> Bytes32 -> ByteString -> Maybe ByteString
expected (GroupId group) nonce = BS.stripPrefix (group <> raw nonce)

request :: Credential -> GroupId -> Bytes32 -> Bytes32 -> ByteString
request c (GroupId group) key nonce = seal Request c [group, raw key, raw nonce]

newtype Cookie = Cookie ByteString

cookieSize :: Int
cookieSize = 8 + 16 + 32

challenged :: Credential -> GroupId -> Bytes32 -> ByteString -> Maybe Cookie
challenged c group nonce datagram = Cookie . BS.take cookieSize <$> (open Challenge c datagram >>= expected group nonce)

proof :: Credential -> GroupId -> Bytes32 -> Bytes32 -> Cookie -> ByteString
proof c (GroupId group) key nonce (Cookie cookie) = seal Proof c [group, raw key, raw nonce, cookie]

data Status
  = -- The peer is installed and has not completed a handshake.
    Installed
  | -- It has.
    Established
  | Refused
  | -- Another key can register.
    Unusable
  deriving (Eq, Enum, Bounded, Show)

replied :: Credential -> GroupId -> Bytes32 -> ByteString -> Maybe Status
replied c group nonce datagram = do
  (status, _) <- open Reply c datagram >>= expected group nonce >>= BS.uncons
  find ((== status) . number) [minBound ..]

-- Held only by the running server: a restart ends all open challenges.
newtype CookieKey = CookieKey ScrubbedBytes

newCookieKey :: IO CookieKey
newCookieKey = CookieKey <$> getRandomBytes 32

-- Milliseconds.
cookieLifetime :: Integer
cookieLifetime = 10000

data Received
  = Answer ByteString
  | Registration Proven
  | -- With the reason, for the metrics.
    Dropped String

-- Only a valid proof makes one.
data Proven = Proven
  { group :: GroupId,
    current :: Bool,
    shared :: Credential,
    key :: Bytes32,
    nonce :: Bytes32
  }

-- The random part keeps cookies of one instant apart.
receive :: CookieKey -> Integer -> ByteString -> SockAddr -> (GroupId -> [(Bool, Credential)]) -> ByteString -> Received
receive (CookieKey secret) now random source credentials datagram
  | BS.length datagram /= datagramSize = Dropped "malformed"
  | otherwise = maybe (Dropped "unauthenticated") handle authenticated
  where
    group = GroupId (BS.copy (BS.take 16 (BS.drop headerSize datagram)))
    authenticated = do
      kind <- find ((== BS.index datagram 1) . number) [Request, Proof]
      (current, c, body) <- firstJust [(current,c,) <$> open kind c datagram | (current, c) <- credentials group]
      let (key, rest) = BS.splitAt 32 (BS.drop 16 body)
          (random', rest') = BS.splitAt 32 rest
      proven <- Proven group current c <$> bytes32 key <*> bytes32 random'
      pure (kind, proven, BS.take cookieSize rest')
    handle (Request, p, _) = Answer (seal Challenge p.shared [identity group, raw p.nonce, issue p (time now <> random)])
    handle (_, p, cookie)
      | constEq cookie (issue p (BS.take 24 cookie)) && fresh now (toInteger (runGet getWord64be (BL.fromStrict (BS.take 8 cookie)))) cookieLifetime = Registration p
      | otherwise = Dropped "unproven"
    issue p stamp = stamp <> authenticate secret (BS.concat [stamp, encodeSource source, identity group, raw p.key, raw p.nonce])
    time = BL.toStrict . runPut . putWord64be . fromInteger
    identity (GroupId bytes) = bytes
    firstJust options = case [x | Just x <- options] of
      x : _ -> Just x
      [] -> Nothing

encodeSource :: SockAddr -> ByteString
encodeSource = \case
  SockAddrInet port address -> encode (4 :: Int) port (putWord32be address)
  SockAddrInet6 port _ (a, b, c, d) scope -> encode (6 :: Int) port (mapM_ putWord32be [a, b, c, d, scope])
  SockAddrUnix path -> B.pack path
  where
    encode family port rest = BL.toStrict . runPut $ do
      putWord16be (fromIntegral family)
      putWord16be (fromIntegral port)
      rest :: Put

conclude :: Proven -> Status -> ByteString
conclude p status = seal Reply p.shared [identity p.group, raw p.nonce, BS.singleton (number status)]
  where
    identity (GroupId bytes) = bytes
