{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- A BEP 44 mutable byte string. Each direction has a different public
-- key. The installation identity and all addresses stay inside the AEAD.
module IDR.Connectivity.Dht.Record
  ( Slot,
    slot,
    key,
    target,
    Item (..),
    seal,
    open,
    clock,
    validFor,
    getContact,
  )
where

import Control.Monad (guard, replicateM, unless, when)
import Crypto.Cipher.AES (AES256)
import Crypto.Cipher.AESGCMSIV qualified as SIV
import Crypto.Cipher.Types (AuthTag (..), cipherInit)
import Crypto.Error (CryptoFailable (..), throwCryptoError)
import Crypto.Hash (Digest, SHA1, SHA256, hash)
import Crypto.KDF.HKDF qualified as HKDF
import Crypto.PubKey.Ed25519 qualified as Ed
import Data.Aeson.Types (parseMaybe)
import Data.Binary.Get
import Data.Binary.Put
import Data.ByteArray qualified as BA
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.IP (IP (..), fromIPv4w, fromIPv6b, toIPv4w, toIPv6b)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Connectivity.Types
import MAlonzo.Code.Choice qualified as Policy

data Slot = Slot Ed.SecretKey Ed.PublicKey AES256

slot :: ByteString -> Maybe Text -> Slot
slot root client = Slot secret (Ed.toPublic secret) (throwCryptoError (cipherInit encryption))
  where
    role = maybe "listener" (("caller/" <>) . TE.encodeUtf8) client
    prk = HKDF.extract ("idr-connectivity/dht/v1" :: ByteString) root :: HKDF.PRK SHA256
    (signing, encryption) = B.splitAt 32 (HKDF.expand prk role 64)
    secret = throwCryptoError (Ed.secretKey signing)

key :: Slot -> ByteString
key (Slot _ public _) = BA.convert public

target :: Slot -> ByteString
target s = BA.convert (hash (key s) :: Digest SHA1)

data Item = Item {serial :: Integer, value :: ByteString, signature :: ByteString}

-- BEP 44 signs the dictionary contents without the enclosing d and e.
signable :: Integer -> ByteString -> ByteString
signable serial value = "3:seqi" <> C.pack (show serial) <> "e1:v" <> C.pack (show (B.length value)) <> ":" <> value

-- Sequence numbers double as authenticated publication times. Ignore
-- old copies even if a stranger keeps republishing them indefinitely.
clock :: IO Integer
clock = floor . (* 1000000) <$> getPOSIXTime

validFor :: Integer -> Integer -> Integer -> Maybe Double
validFor now seen serial = do
  let oldest = max 0 (now - 300000000)
  guard (serial > 0 && serial <= 0x7fffffffffffffff && Policy.fresh oldest (now + 60000000) seen serial)
  pure (fromIntegral (serial - oldest) / 1e6)

seal :: Slot -> Integer -> Advert -> IO Item
seal (Slot secret public cipher) serial ad = do
  nonce <- SIV.generateNonce
  let (tag, ciphertext) = SIV.encrypt cipher nonce (C.pack (show serial)) (encode ad)
      value = BA.convert nonce <> BA.convert tag <> ciphertext
      signature = BA.convert (Ed.sign secret public (signable serial value))
  pure (Item serial value signature)

open :: Slot -> Item -> Maybe Advert
open (Slot _ public cipher) (Item serial value signature) = do
  guard (B.length value == payloadSize + 28)
  CryptoPassed sig <- pure (Ed.signature signature)
  guard (Ed.verify public (signable serial value) sig)
  let (iv, body) = B.splitAt 12 value
      (tag, ciphertext) = B.splitAt 16 body
  CryptoPassed nonce <- pure (SIV.nonce iv)
  plaintext <- SIV.decrypt cipher nonce (C.pack (show serial)) ciphertext (AuthTag (BA.convert tag))
  either (const Nothing) (\(_, _, result) -> result) (runGetOrFail decode (L.fromStrict plaintext))

-- Keep the whole KRPC datagram under 1024 bytes, including twelve IPv6
-- candidates, and do not disclose their number or families by length.
payloadSize :: Int
payloadSize = 1 + 32 + 2 + 1 + candidateLimit * 20

encode :: Advert -> ByteString
encode (Advert (Identity ident) candidates budget hint) =
  let bytes = L.toStrict $ runPut $ do
        putWord8 1
        putByteString ident
        putWord16be (maybe 0 fromIntegral budget)
        putWord8 (fromIntegral (length candidates))
        mapM_ putCandidate candidates
      space = payloadSize - B.length bytes
      -- Old readers ignore the padding. Never drop a candidate to
      -- make room for a hint or change the signed item's length.
      extra = case hint of Just (RelayId tag) | B.length tag <= space -> tag; _ -> B.empty
   in bytes <> extra <> B.replicate (space - B.length extra) 0
  where
    putCandidate (Candidate kind (Contact ip port)) = do
      putWord8 (case kind of Local -> 0; Mapped -> 1; Relayed -> 2)
      case ip of
        IPv4 a -> putWord8 4 >> putWord32be (fromIPv4w a)
        IPv6 a -> putWord8 6 >> mapM_ (putWord8 . fromIntegral) (fromIPv6b a)
      putWord16be port

decode :: Get (Maybe Advert)
decode = do
  version <- getWord8
  unless (version == 1) (fail "unknown DHT advertisement")
  ident <- Identity <$> getByteString 32
  budget <- fromIntegral <$> getWord16be
  count <- fromIntegral <$> getWord8
  when (count > candidateLimit) (fail "too many candidates")
  candidates <- replicateM count getCandidate
  hint <- relayIdFrom . L.toStrict . L.take 8 <$> getRemainingLazyByteString
  pure (parseMaybe (parseAdvert ident candidates (if budget == 0 then Nothing else Just budget)) hint)
  where
    getCandidate = do
      kind <-
        getWord8 >>= \case
          0 -> pure Local
          1 -> pure Mapped
          2 -> pure Relayed
          _ -> fail "unknown candidate"
      family <- getWord8
      unless (family == 4 || family == 6) (fail "unknown family")
      Candidate kind <$> getContact (family == 6)

getContact :: Bool -> Get Contact
getContact v6 = do
  ip <- if v6 then IPv6 . toIPv6b . map fromIntegral . B.unpack <$> getByteString 16 else IPv4 . toIPv4w <$> getWord32be
  port <- getWord16be
  when (port == 0) (fail "zero port")
  pure (Contact ip port)
