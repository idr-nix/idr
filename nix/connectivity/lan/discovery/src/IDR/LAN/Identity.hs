-- Discovery identities, and the challenge that proves one at an address.
module IDR.LAN.Identity
  ( Identity,
    Public (..),
    parseIdentity,
    parsePublic,
    publicOf,
    publicText,
    Nonce,
    newNonce,
    encodeChallenge,
    decodeChallenge,
    answerChallenge,
    Verdict (..),
    checkAnswer,
  )
where

import Control.Monad (guard)
import Crypto.Error (CryptoFailable (..), maybeCryptoError)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.PubKey.Ed25519 qualified as Ed25519
import Crypto.Random (getRandomBytes)
import Data.ByteArray (convert)
import Data.ByteArray.Encoding (Base (Base64), convertFromBase, convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.IP (IP (IPv4, IPv6), fromIPv4, fromIPv6b)

-- The ID is a digest of the key, as endpoint-type.nix derives it.
data Public = Public {ident :: ByteString, key :: Ed25519.PublicKey} deriving (Eq)

instance Ord Public where compare a b = compare a.ident b.ident

data Identity = Identity {public :: Public, secret :: Ed25519.SecretKey}

publicOf :: Identity -> Public
publicOf identity = identity.public

publicText :: Public -> ByteString
publicText public = convertToBase Base64 public.key

fromKey :: Ed25519.PublicKey -> Public
fromKey key = Public (B.take 32 (B.pack (show digest))) key
  where
    digest = hash ("idr-lan-discovery:" <> convertToBase Base64 key :: ByteString) :: Digest SHA256

parsePublic :: ByteString -> Either String Public
parsePublic text = maybe (Left "invalid public key") Right $ do
  bytes <- either (const Nothing) Just (convertFromBase Base64 (B.strip text)) :: Maybe ByteString
  fromKey <$> maybeCryptoError (Ed25519.publicKey bytes)

-- An unencrypted PKCS #8 file, as openssl genpkey writes it.
parseIdentity :: ByteString -> Either String Identity
parseIdentity pem = do
  body <- case B.lines (B.strip pem) of
    first : rest@(_ : _)
      | B.strip first == "-----BEGIN PRIVATE KEY-----",
        B.strip (last rest) == "-----END PRIVATE KEY-----" ->
          Right (B.concat (map B.strip (init rest)))
    _ -> Left malformed
  der <- either (const (Left malformed)) Right (convertFromBase Base64 body) :: Either String ByteString
  seed <- maybe (Left malformed) Right (BS.stripPrefix ed25519 der)
  case Ed25519.secretKey seed of
    CryptoPassed secret -> Right (Identity (fromKey (Ed25519.toPublic secret)) secret)
    CryptoFailed _ -> Left malformed
  where
    malformed = "expected an unencrypted Ed25519 private key in PKCS #8 PEM"
    ed25519 = BS.pack [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]

newtype Nonce = Nonce ByteString deriving (Eq)

newNonce :: IO Nonce
newNonce = Nonce <$> getRandomBytes 32

-- The padding makes a challenge as long as its answer, so that an answer to
-- a forged source amplifies nothing.
encodeChallenge :: Public -> Nonce -> ByteString
encodeChallenge public (Nonce nonce) = BS.concat [question, public.ident, nonce, BS.replicate 64 0]

decodeChallenge :: ByteString -> Maybe (ByteString, Nonce)
decodeChallenge bytes = do
  rest <- BS.stripPrefix question bytes
  guard (BS.length rest == 128)
  let (ident, more) = BS.splitAt 32 rest
  pure (ident, Nonce (BS.take 32 more))

question, reply :: ByteString
question = "IDRLANC1"
reply = "IDRLANA1"

-- The address is the one that the challenge arrived at. A machine that
-- relays the challenge from an address of its own gets a signature for the
-- wrong address.
statement :: Public -> Nonce -> IP -> ByteString
statement public (Nonce nonce) ip = BS.concat ["idr-lan-discovery-answer-v1\0", public.ident, nonce, address]
  where
    address = case ip of
      IPv4 a -> BS.pack (4 : map fromIntegral (fromIPv4 a))
      IPv6 a -> BS.pack (6 : map fromIntegral (fromIPv6b a))

answerChallenge :: Identity -> Nonce -> IP -> ByteString
answerChallenge identity nonce@(Nonce bytes) ip =
  BS.concat [reply, identity.public.ident, bytes, convert signature]
  where
    signature = Ed25519.sign identity.secret identity.public.key (statement identity.public nonce ip)

data Verdict = Proven | Forged | Unrelated deriving (Eq)

checkAnswer :: Public -> Nonce -> IP -> ByteString -> Verdict
checkAnswer public nonce@(Nonce bytes) ip answer = case BS.stripPrefix (BS.concat [reply, public.ident, bytes]) answer of
  Nothing -> Unrelated
  Just signature -> case Ed25519.signature signature of
    CryptoPassed s | Ed25519.verify public.key (statement public nonce ip) s -> Proven
    _ -> Forged
