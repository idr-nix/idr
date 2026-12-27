-- | STUN messages (RFC 8489) with the attributes that TURN (RFC 8656) uses,
-- and ChannelData frames.
module IDR.Connectivity.Turn.Message
  ( Class (..),
    Method (..),
    Attribute (..),
    Message (..),
    Key,
    longTermKey,
    encode,
    decode,
    authentic,
    unknownRequired,
    find,
    findAddress,
    findWord32,
    errorCode,
    addressValue,
    word32,
    channelFrame,
    channelContent,
    splitFrames,
    padding,
    retransmissions,
  )
where

import Control.Monad (guard, replicateM)
import Crypto.Hash (Digest, MD5, SHA1, hash)
import Crypto.MAC.HMAC (HMAC, hmac)
import Data.Binary.Get (Get, getByteString, getWord16be, getWord32be, getWord8, isEmpty, runGetOrFail, skip)
import Data.Bits (complement, shiftL, shiftR, xor, (.&.), (.|.))
import Data.ByteArray (constEq, convert)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, byteString, toLazyByteString, word16BE, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.Word (Word16, Word32)
import Network.Socket (SockAddr (..), hostAddressToTuple, tupleToHostAddress)

data Class = Request | Indication | Success | Failure
  deriving stock (Eq)

data Method = Binding | Allocate | Refresh | Data | ChannelBind | OtherMethod Word16
  deriving stock (Eq)

data Attribute
  = MappedAddress
  | UserName
  | MessageIntegrity
  | ErrorCode
  | ChannelNumber
  | Lifetime
  | XorPeerAddress
  | Payload
  | Realm
  | Nonce
  | XorRelayedAddress
  | RequestedAddressFamily
  | RequestedTransport
  | XorMappedAddress
  | OtherAttribute Word16
  deriving stock (Eq)

data Message = Message
  { kind :: Class,
    method :: Method,
    -- | 12 bytes.
    transaction :: ByteString,
    -- | Those that the integrity covers, or all without one.
    attributes :: [(Attribute, ByteString)],
    -- | The bytes that a MESSAGE-INTEGRITY covers, and its value.
    integrity :: Maybe (ByteString, ByteString)
  }

type Key = Digest MD5

-- | The only key derivation and integrity that coturn accepts.
longTermKey :: ByteString -> ByteString -> ByteString -> Key
longTermKey username realm password = hash (BS.intercalate ":" [username, realm, password])

methodNumber :: Method -> Word16
methodNumber = \case
  Binding -> 0x001
  Allocate -> 0x003
  Refresh -> 0x004
  Data -> 0x007
  ChannelBind -> 0x009
  OtherMethod n -> n

toMethod :: Word16 -> Method
toMethod = \case
  0x001 -> Binding
  0x003 -> Allocate
  0x004 -> Refresh
  0x007 -> Data
  0x009 -> ChannelBind
  n -> OtherMethod n

classBits :: Class -> Word16
classBits = \case
  Request -> 0x0000
  Indication -> 0x0010
  Success -> 0x0100
  Failure -> 0x0110

toClass :: Word16 -> Class
toClass t = case t .&. 0x0110 of
  0x0000 -> Request
  0x0010 -> Indication
  0x0100 -> Success
  _ -> Failure

attributeNumber :: Attribute -> Word16
attributeNumber = \case
  MappedAddress -> 0x0001
  UserName -> 0x0006
  MessageIntegrity -> 0x0008
  ErrorCode -> 0x0009
  ChannelNumber -> 0x000C
  Lifetime -> 0x000D
  XorPeerAddress -> 0x0012
  Payload -> 0x0013
  Realm -> 0x0014
  Nonce -> 0x0015
  XorRelayedAddress -> 0x0016
  RequestedAddressFamily -> 0x0017
  RequestedTransport -> 0x0019
  XorMappedAddress -> 0x0020
  OtherAttribute n -> n

toAttribute :: Word16 -> Attribute
toAttribute = \case
  -- Some servers include this legacy address alongside XOR-MAPPED-ADDRESS.
  0x0001 -> MappedAddress
  0x0006 -> UserName
  0x0008 -> MessageIntegrity
  0x0009 -> ErrorCode
  0x000C -> ChannelNumber
  0x000D -> Lifetime
  0x0012 -> XorPeerAddress
  0x0013 -> Payload
  0x0014 -> Realm
  0x0015 -> Nonce
  0x0016 -> XorRelayedAddress
  0x0017 -> RequestedAddressFamily
  0x0019 -> RequestedTransport
  0x0020 -> XorMappedAddress
  n -> OtherAttribute n

cookie :: Word32
cookie = 0x2112A442

strict :: Builder -> ByteString
strict = BL.toStrict . toLazyByteString

padding :: Int -> Int
padding n = negate n .&. 3

-- | A message, signed when given a key.
encode :: Maybe Key -> Class -> Method -> ByteString -> [(Attribute, ByteString)] -> ByteString
encode key kind method transaction attributes = case key of
  Nothing -> unsigned 0
  Just k -> let covered = unsigned (4 + macLength) in covered <> attribute (MessageIntegrity, mac k covered)
  where
    body = foldMap attribute attributes
    unsigned extra = header (classBits kind .|. methodNumber method) (BS.length body + extra) transaction <> body
    attribute (name, value) =
      strict (word16BE (attributeNumber name) <> word16BE (fromIntegral (BS.length value)) <> byteString value)
        <> BS.replicate (padding (BS.length value)) 0

header :: Word16 -> Int -> ByteString -> ByteString
header type' size transaction = strict (word16BE type' <> word16BE (fromIntegral size) <> word32BE cookie <> byteString transaction)

macLength :: Int
macLength = 20

mac :: Key -> ByteString -> ByteString
mac key covered = convert (hmac key covered :: HMAC SHA1)

-- | A datagram or frame that is exactly one well-formed message.
decode :: ByteString -> Maybe Message
decode bytes = do
  (type', size, transaction) <- get prefix bytes
  guard (type' < 0x4000 && size .&. 3 == 0 && size == BS.length bytes - 20)
  let body = BS.drop 20 bytes
  (attributes, signed) <- get (fields 0) body
  Just
    Message
      { kind = toClass type',
        method = toMethod (type' .&. complement 0x0110),
        transaction,
        attributes,
        integrity = do
          (end, value) <- signed
          Just (header type' (end + 4 + macLength) transaction <> BS.take end body, value)
      }
  where
    prefix = do
      type' <- getWord16be
      size <- getWord16be
      magic <- getWord32be
      if magic == cookie then (type',fromIntegral size,) <$> getByteString 12 else fail "no STUN message"
    -- What follows the integrity is not authentic and left unread.
    fields :: Int -> Get ([(Attribute, ByteString)], Maybe (Int, ByteString))
    fields at =
      isEmpty >>= \case
        True -> pure ([], Nothing)
        False -> do
          name <- toAttribute <$> getWord16be
          size <- fromIntegral <$> getWord16be
          value <- getByteString size
          skip (padding size)
          if name == MessageIntegrity
            then pure ([], Just (at, value))
            else do
              (rest, signed) <- fields (at + 4 + size + padding size)
              pure ((name, value) : rest, signed)

get :: Get a -> ByteString -> Maybe a
get parser bytes = case runGetOrFail parser (BL.fromStrict bytes) of
  Right (_, _, value) -> Just value
  Left _ -> Nothing

authentic :: Key -> (ByteString, ByteString) -> Bool
authentic key (covered, value) = constEq (mac key covered) value

-- | Whether the message holds an attribute that its reader must understand
-- and this module does not know.
unknownRequired :: Message -> Bool
unknownRequired message = or [n < 0x8000 | (OtherAttribute n, _) <- message.attributes]

find :: Attribute -> Message -> Maybe ByteString
find name message = lookup name message.attributes

errorCode :: Message -> Maybe Int
errorCode message = do
  value <- find ErrorCode message
  (hundreds, rest) <- get (skip 2 >> (,) <$> getWord8 <*> getWord8) value
  guard (rest < 100)
  Just (fromIntegral (hundreds .&. 7) * 100 + fromIntegral rest)

findWord32 :: Attribute -> Message -> Maybe Word32
findWord32 name message = get getWord32be =<< find name message

word32 :: Word32 -> ByteString
word32 = strict . word32BE

-- | The value of an XOR-...-ADDRESS attribute.
addressValue :: ByteString -> SockAddr -> Maybe ByteString
addressValue transaction = \case
  SockAddrInet port host -> Just (value 1 (fromIntegral port) (let (a, b, c, d) = hostAddressToTuple host in BS.pack [a, b, c, d]))
  SockAddrInet6 port _ (a, b, c, d) _ -> Just (value 2 (fromIntegral port) (strict (foldMap word32BE [a, b, c, d])))
  SockAddrUnix _ -> Nothing
  where
    value family port host = strict (word16BE family <> word16BE (port `xor` portMask)) <> mask transaction host

portMask :: Word16
portMask = fromIntegral (cookie `shiftR` 16)

mask :: ByteString -> ByteString -> ByteString
mask transaction host = BS.packZipWith xor host (strict (word32BE cookie) <> transaction)

findAddress :: Attribute -> Message -> Maybe SockAddr
findAddress name message = do
  value <- find name message
  (family, port) <- get (skip 1 >> (,) <$> getWord8 <*> getWord16be) value
  let host = mask message.transaction (BS.drop 4 value)
      at = fromIntegral (port `xor` portMask)
  case (family, BS.length value) of
    (1, 8) | [a, b, c, d] <- BS.unpack host -> Just (SockAddrInet at (tupleToHostAddress (a, b, c, d)))
    (2, 20) ->
      get (replicateM 4 getWord32be) host >>= \case
        [a, b, c, d] -> Just (SockAddrInet6 at 0 (a, b, c, d) 0)
        _ -> Nothing
    _ -> Nothing

-- | A ChannelData frame without padding, which only streams need.
channelFrame :: Int -> ByteString -> ByteString
channelFrame number content = BS.concat [BS.pack [byte (number `shiftR` 8), byte number, byte (size `shiftR` 8), byte size], content]
  where
    size = BS.length content
    byte = fromIntegral

channelContent :: ByteString -> Maybe (Int, ByteString)
channelContent frame = do
  (number, size) <- sizes frame
  guard (number >= 0x4000 && number < 0x5000 && size <= BS.length frame - 4)
  Just (number, BS.take size (BS.drop 4 frame))

sizes :: ByteString -> Maybe (Int, Int)
sizes bytes
  | BS.length bytes < 4 = Nothing
  | otherwise = Just (word 0, word 2)
  where
    word at = (fromIntegral (BS.index bytes at) `shiftL` 8) .|. fromIntegral (BS.index bytes (at + 1))

-- | The complete frames at the front of a stream, and the rest, or nothing
-- when the stream holds something else.
splitFrames :: ByteString -> Maybe ([ByteString], ByteString)
splitFrames bytes = case sizes bytes of
  Nothing -> Just ([], bytes)
  Just (first, size) -> do
    guard (first < 0x5000)
    let total = if first < 0x4000 then 20 + size else 4 + size + padding size
    if BS.length bytes < total
      then Just ([], bytes)
      else do
        (frames, rest) <- splitFrames (BS.drop total bytes)
        Just (BS.take total bytes : frames, rest)

-- | How long to wait for an answer, in microseconds, after sending a request
-- again each time. Shorter than RFC 8489's 39.5 seconds, for a caller that has
-- other ways to try.
retransmissions :: [Int]
retransmissions = [500000, 1000000, 2000000, 4000000]
