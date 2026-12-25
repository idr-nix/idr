-- UDP over IPv4 or IPv6 without IP options, extension headers or fragments.
-- The contents of a datagram start with its two ports, as in the UDP header.
module IDR.Connectivity.Datagram.Packet (Datagram (..), decode, encode, largest) where

import Data.Bits (shiftL, shiftR, (.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (unsafeCreate)
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.IP (IP (IPv4, IPv6), fromIPv4w, fromIPv6w, toIPv4w, toIPv6w)
import Data.Maybe (isJust)
import Data.Word (Word16, Word32, Word64, Word8, byteSwap16, byteSwap32)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable, peekByteOff, pokeByteOff)
import GHC.ByteOrder (ByteOrder (BigEndian, LittleEndian), targetByteOrder)
import MAlonzo.Code.IDR.Connectivity.Datagram.Kernel qualified as Kernel

data Datagram = Datagram {source :: !IP, destination :: !IP, contents :: !ByteString}

largest :: Int
largest = 65535

remaining :: Int -> Int -> Maybe Int
remaining taken size = fromInteger <$> Kernel.remaining (toInteger taken) (toInteger size)

big16 :: Word16 -> Word16
big16 = case targetByteOrder of BigEndian -> id; LittleEndian -> byteSwap16

big32 :: Word32 -> Word32
big32 = case targetByteOrder of BigEndian -> id; LittleEndian -> byteSwap32

get8 :: Ptr Word8 -> Int -> IO Word8
get8 = peekByteOff

get16 :: Ptr Word8 -> Int -> IO Word16
get16 p i = big16 <$> peekByteOff p i

get32 :: Ptr Word8 -> Int -> IO Word32
get32 p i = big32 <$> peekByteOff p i

put :: (Storable a) => Ptr Word8 -> Int -> a -> IO ()
put = pokeByteOff

-- RFC 1071. 32-bit words add up to the same ones' complement sum. The
-- largest packet has 16384 of them, far from overflowing 64 bits.
total :: Ptr Word8 -> Int -> Int -> IO Word64
total p start size = go start 0
  where
    end = start + size
    go !i !acc
      | i + 4 <= end = get32 p i >>= go (i + 4) . (acc +) . fromIntegral
      | i + 2 <= end = get16 p i >>= go (i + 2) . (acc +) . (`shiftL` 16) . fromIntegral
      | i < end = (acc +) . (`shiftL` 8) . fromIntegral <$> get8 p i
      | otherwise = pure acc

fold :: Word64 -> Word16
fold n
  | n < 0x10000 = fromIntegral n
  | otherwise = fold ((n .&. 0xffff) + (n `shiftR` 16))

-- The checksum over a UDP datagram, its addresses, protocol and length.
udpTotal :: Ptr Word8 -> Int -> Int -> Int -> IO Word64
udpTotal p addresses header size = do
  pseudo <- total p addresses (header - addresses)
  body <- total p header size
  pure (pseudo + body + 17 + fromIntegral size)

-- Read a whole IP packet. The result shares no memory with the buffer.
decode :: Ptr Word8 -> Int -> IO (Maybe Datagram)
decode p received
  | received < 1 = pure Nothing
  | otherwise =
      get8 p 0 >>= \case
        0x45 -> datagram 20 12 True ipv4Valid (IPv4 . toIPv4w <$> get32 p 12) (IPv4 . toIPv4w <$> get32 p 16)
        v | v .&. 0xf0 == 0x60 -> datagram 40 8 False ipv6Valid (ipv6 8) (ipv6 24)
        _ -> pure Nothing
  where
    ipv4Valid = do
      size <- get16 p 2
      -- More fragments, the fragment offset and the reserved bit.
      fragment <- get16 p 6
      protocol <- get8 p 9
      checksum <- total p 0 20
      pure (fromIntegral size == received && fragment .&. 0xbfff == 0 && protocol == 17 && fold checksum == 0xffff)
    ipv6Valid = do
      size <- get16 p 4
      next <- get8 p 6
      pure (fromIntegral size == received - 40 && next == 17)
    ipv6 i = do
      !a <- get32 p i
      !b <- get32 p (i + 4)
      !c <- get32 p (i + 8)
      !d <- get32 p (i + 12)
      pure (IPv6 (toIPv6w (a, b, c, d)))
    datagram header addresses optional valid from to = case remaining (header + 8) received of
      Nothing -> pure Nothing
      Just size -> do
        ok <- valid
        udp <- get16 p (header + 4)
        checksum <- get16 p (header + 6)
        sound <-
          if checksum == 0
            then pure optional
            else (== 0xffff) . fold <$> udpTotal p addresses header (size + 8)
        if not (ok && sound && fromIntegral udp == size + 8)
          then pure Nothing
          else do
            !s <- from
            !d <- to
            -- Move the ports next to the payload, over the length and checksum.
            ports <- get32 p header
            put p (header + 4) (big32 ports)
            Just . Datagram s d <$> BS.packCStringLen (castPtr (p `plusPtr` (header + 4)), size + 4)

-- Nothing when the addresses differ in family, the ports are missing or the
-- packet would be too large.
encode :: Datagram -> Maybe ByteString
encode (Datagram from to contents) = do
  size <- remaining 4 (BS.length contents)
  case (from, to) of
    (IPv4 s, IPv4 d) -> packet 20 12 size $ \p -> do
      put p 0 (big32 (0x45000000 + fromIntegral (28 + size)))
      -- Never fragmented, so it needs no identification.
      put p 4 (big32 0x00004000)
      put p 8 (big32 0x40110000)
      put p 12 (big32 (fromIPv4w s))
      put p 16 (big32 (fromIPv4w d))
      total p 0 20 >>= put p 10 . big16 . (0xffff -) . fold
    (IPv6 s, IPv6 d) -> packet 40 8 size $ \p -> do
      put p 0 (big32 0x60000000)
      put p 4 (big32 (fromIntegral (8 + size) `shiftL` 16 + 0x1140))
      ipv6 p 8 (fromIPv6w s)
      ipv6 p 24 (fromIPv6w d)
    _ -> Nothing
  where
    ipv6 p i (a, b, c, d) = do
      put p i (big32 a)
      put p (i + 4) (big32 b)
      put p (i + 8) (big32 c)
      put p (i + 12) (big32 d)
    packet header addresses size writeHeader
      | not (isJust (remaining whole largest)) = Nothing
      | otherwise = Just . unsafeCreate whole $ \p -> do
          () <- writeHeader p
          unsafeUseAsCString contents $ \bytes -> do
            copyBytes (p `plusPtr` header) bytes 4
            copyBytes (p `plusPtr` (header + 8)) (bytes `plusPtr` 4) size
          put p (header + 4) (big32 (fromIntegral (8 + size) `shiftL` 16))
          checksum <- (0xffff -) . fold <$> udpTotal p addresses header (8 + size)
          -- Zero would mean that there is no checksum.
          put p (header + 6) (big16 (if checksum == 0 then 0xffff else checksum))
      where
        whole = header + 8 + size
