{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- A broker can repeat, delay and originate messages. An introduction
-- only supplies candidates. The same challenge on the actual data socket
-- must make a round trip before a candidate can carry service traffic.
module IDR.Connectivity.Check
  ( Credentials,
    localIdentity,
    load,
    reload,
    Role (..),
    roles,
    dhtSecrets,
    relayId,
    replyRelay,
    subject,
    Step (..),
    Message (..),
    create,
    decodeCheck,
    verify,
    control,
    token,
    matches,
  )
where

import Control.Monad (forM, guard, unless)
import Crypto.Error (CryptoFailable (..))
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.MAC.HMAC (HMAC, hmac)
import Crypto.PubKey.Ed25519 qualified as Ed
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (parseJSON), ToJSON (toJSON), decodeStrict', encode)
import Data.ByteArray qualified as BA
import Data.ByteArray.Encoding qualified as Encoding
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base16 qualified as Hex
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isNothing)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.State (Held (..), encodeState, readHeld)
import IDR.Connectivity.Types

data Credentials = Credentials Ed.SecretKey ByteString (Map Text [ByteString])

data Role = Listener | Caller deriving (Eq, Show)

localIdentity :: Credentials -> Identity
localIdentity (Credentials sk _ _) = Identity (BA.convert (Ed.toPublic sk))

roles :: Config -> Map Text Role
roles cfg = (Caller <$ cfg.peers) <> (Listener <$ cfg.publish)

load :: Config -> IO Credentials
load cfg = do
  let file = "/var/lib/idr-connectivity/identity.json"
  raw <-
    readHeld 1 parseJSON file >>= \case
      Absent -> do
        bytes <- getRandomBytes 32
        out <- File.privateFile file
        File.write File.Durable (Just 0o600) out (encodeState 1 (T.decodeUtf8 (Hex.encode bytes)))
        pure bytes
      Held encoded -> either fail pure (Hex.decode (T.encodeUtf8 encoded))
      Unusable _ -> fail "Cannot read the stored connectivity identity"
  key <- case Ed.secretKey raw of
    CryptoPassed sk -> pure sk
    CryptoFailed _ -> fail "Invalid connectivity identity"
  salt <- getRandomBytes 32
  reload cfg (Credentials key salt M.empty)

reload :: Config -> Credentials -> IO Credentials
reload cfg (Credentials key salt _) = do
  let files = M.map (\p -> (p.psk, p.previous)) cfg.publish <> M.map (\p -> (p.psk, p.previous)) cfg.peers
  groups <- forM files $ \(current, previous) -> fmap nub $ forM (current : maybe [] pure previous) $ \p -> do
    bytes <- B.dropWhileEnd (\c -> c == 10 || c == 13) <$> File.readRegularFile p
    unless (B.length bytes >= 16) (fail "A connectivity PSK must contain at least 16 bytes")
    pure (authenticate bytes "idr-connectivity/v1/introduction")
  pure (Credentials key salt groups)

authenticate :: ByteString -> ByteString -> ByteString
authenticate key payload = BA.convert (hmac key payload :: HMAC SHA256)

-- Introduction tags always cover a packet beginning with the binary
-- marker. The DHT has its own keys per grant, including during rotation.
dhtSecrets :: Credentials -> Text -> [ByteString]
dhtSecrets (Credentials _ _ groups) name =
  [authenticate key ("idr-connectivity/v1/dht/" <> T.encodeUtf8 name) | key <- M.findWithDefault [] name groups]

-- Names and login groups are local to each client. The expected
-- realm and ports also match when one client uses a DNS alias.
relayId :: TurnServer -> RelayId
relayId server =
  let realm = Text.toLower (fromMaybe (Text.pack server.domain) server.realm)
      label = L.toStrict (encode (realm, server.port, server.tlsPort))
   in RelayId (B.cons 1 (B.take 7 (BA.convert (hash label :: Digest SHA256))))

-- A subject is a mailbox, not a credential. It remains stable across
-- rotations so the receiver need not change subscriptions before a peer.
subject :: Credentials -> Either Text Identity -> ByteString
subject _ target =
  "idr.connectivity." <> case target of
    Left name -> C.pack (show (hash ("offer/" <> T.encodeUtf8 name) :: Digest SHA256))
    Right ident -> T.encodeUtf8 (identityText ident)

data Step = Query | Answer | Confirm deriving (Eq, Show, Generic, ToJSON, FromJSON)

data Message = Message
  { step :: Step,
    group :: Maybe Text,
    recipient :: Maybe Identity,
    advert :: Advert,
    challenge :: Text,
    response :: Text,
    shared :: Bool,
    requireShared :: Bool,
    blocked :: Bool
  }
  deriving (Eq, Show)

-- Positional fields on the wire leave room for all twelve candidates
-- and both authenticators even at IPv6's minimum MTU, including TURN
-- over DTLS. The datagram marker versions this representation.
instance ToJSON Message where
  toJSON m =
    let pack (Candidate kind (Contact ip port)) = (kind, show ip, port)
        a = m.advert
     in toJSON
          ( m.step,
            m.group,
            m.recipient,
            (a.identity, map pack a.candidates, a.relayBudget),
            m.challenge,
            m.response,
            m.shared,
            m.requireShared,
            m.blocked
          )

instance FromJSON Message where
  parseJSON v = do
    (action, name, target, (ident, entries, budget), challenge, response, shared, requireShared, blocked) <- parseJSON v
    destinations <- mapM (\(kind, ip, port) -> Candidate kind <$> parseContact ip port) entries
    ad <- parseAdvert ident destinations budget Nothing
    pure (Message action name target ad challenge response shared requireShared blocked)

-- A source port of zero is never a service datagram. Keep the version
-- outside the payload so an unknown format cannot be parsed as traffic.
marker :: ByteString
marker = "\0\0IDR\1"

control :: ByteString -> Bool
control = B.isPrefixOf marker

create :: Credentials -> Message -> ByteString
create (Credentials key _ groups) msg =
  let body = marker <> L.toStrict (encode msg)
      signature = BA.convert (Ed.sign key (Ed.toPublic key) body)
      signed = body <> signature
      tags = [authenticate k signed | Just name <- [msg.group], k <- M.findWithDefault [] name groups]
   in signed <> B.concat (take 2 (tags ++ repeat (B.replicate 32 0)))

decodeCheck :: ByteString -> Maybe Message
decodeCheck packet = do
  let size = B.length packet - B.length marker - 128
  guard (control packet && B.length packet <= 1400 && size > 0)
  decodeStrict' (B.take size (B.drop (B.length marker) packet))

verify :: Credentials -> Map Text Role -> Set Identity -> ByteString -> Message -> Bool
verify credentials@(Credentials _ _ groups) known trusted packet msg =
  let sender@(Identity pk) = msg.advert.identity
      (signed, tags) = B.splitAt (B.length packet - 64) packet
      (current, prior) = B.splitAt 32 tags
      (body, signature) = B.splitAt (B.length signed - 64) signed
      authorized = case msg.group of
        Nothing -> S.member sender trusted
        Just name -> case (M.lookup name groups, M.lookup name known) of
          (Just secrets, Just role) ->
            (role == Listener || msg.recipient == Just (localIdentity credentials))
              && any (\secret -> let valid = authenticate secret signed in BA.constEq current valid || BA.constEq prior valid) secrets
          _ -> False
   in sender /= localIdentity credentials
        && ( msg.recipient == Just (localIdentity credentials)
               || (isNothing msg.recipient && msg.step == Query && maybe False (\n -> M.lookup n known == Just Listener) msg.group)
           )
        && authorized
        && case (Ed.publicKey pk, Ed.signature signature) of
          (CryptoPassed public, CryptoPassed sig) -> Ed.verify public body sig
          _ -> False

-- Stateless, address-bound challenges expire after two ten-second windows.
-- No clock synchronization between machines is required.
-- A v1 peer echoes the 32 characters of an answer challenge verbatim.
-- Base64 leaves room for the relay hint in broker answers while keeping
-- the entire 16-byte authenticator. Other challenges keep their encoding.
token :: Credentials -> Double -> ByteString -> Maybe RelayId -> Text
token (Credentials _ salt _) time key hint =
  let prefix = C.pack (show (floor (time / 10) :: Integer)) <> "/" <> key
      proof body = B.take 16 (authenticate salt body)
   in T.decodeUtf8 $ case hint of
        Nothing -> Hex.encode (proof prefix)
        Just (RelayId tag) -> Encoding.convertToBase Encoding.Base64 (tag <> proof (prefix <> tag))

replyRelay :: Text -> Maybe RelayId
replyRelay challenge = do
  guard (Text.isPrefixOf "A" challenge)
  Right bytes <- pure (Encoding.convertFromBase Encoding.Base64 (T.encodeUtf8 challenge))
  guard (B.length bytes == 24)
  relayIdFrom (B.take 8 bytes)

matches :: Credentials -> Double -> ByteString -> Maybe RelayId -> Text -> Bool
matches creds now key hint answer = any (\t -> BA.constEq (T.encodeUtf8 answer) (T.encodeUtf8 (token creds t key hint))) [now, now - 10]
