{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Types where

import Control.Applicative ((<|>))
import Control.Monad (guard, unless)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base16 qualified as Hex
import Data.IP
import Data.List.NonEmpty (NonEmpty)
import Data.Map.Strict (Map)
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word16)
import GHC.Generics (Generic)
import IDR.Underlay.Transport qualified as Transport
import Network.Socket (SockAddr (..))
import Network.URI (isIPv4address, isIPv6address)
import System.Clock (Clock (Boottime), getTime, toNanoSecs)
import Text.Read (readMaybe)

data Ports = Ports {from :: Word16, to :: Word16} deriving (Generic, FromJSON, Eq, Ord, Show)

-- Both directions use the service port, never the ephemeral return port.
data Activity = Activity !(Set Word16) !(Set Word16)

quiet :: Activity
quiet = Activity mempty mempty

data Group = Group {psk :: FilePath, previous :: Maybe FilePath, ports :: [Word16], setupPorts :: [Word16]} deriving (Generic, FromJSON)

-- The workspace address has zeros where a local VM has its workspace ID.
data Request = Request {psk :: FilePath, previous :: Maybe FilePath, ports :: [Word16], setupPorts :: [Word16], port :: Word16, lan :: Maybe Text, addresses :: [String], workspace :: Maybe String} deriving (Generic, FromJSON)

data StunServer = StunServer
  { name :: Text,
    domain :: String,
    caFile :: Maybe FilePath,
    port :: Word16,
    tlsPort :: Maybe Word16
  }
  deriving (Generic, FromJSON)

data TurnServer = TurnServer
  { name :: Text,
    priority :: Int,
    domain :: String,
    usernames :: NonEmpty Text,
    realm :: Maybe Text,
    caFile :: Maybe FilePath,
    port :: Word16,
    tlsPort :: Word16,
    password :: FilePath,
    previous :: FilePath
  }
  deriving (Generic, FromJSON)

data NatsServer = NatsServer
  { name :: Text,
    domain :: String,
    group :: Text,
    caFile :: Maybe FilePath,
    port :: Word16,
    password :: FilePath,
    previous :: FilePath
  }
  deriving (Generic, FromJSON)

data Bootstrap = Bootstrap {name :: Text, domain :: String, port :: Word16}
  deriving (Generic, FromJSON)

data DhtConfig = DhtConfig
  { bootstrap :: NonEmpty Bootstrap,
    listeners :: Map Text [Text],
    callers :: Map Text Text
  }
  deriving (Generic, FromJSON)

data Config = Config
  { listenPort :: Word16,
    network :: Bool,
    mesh :: Bool,
    publicAddresses :: [String],
    allowedPorts :: [Ports],
    ipv4Prefix :: String,
    ipv6Prefix :: Transport.Prefix,
    maxPeers :: Int,
    stun :: [StunServer],
    turn :: [TurnServer],
    nats :: [NatsServer],
    dht :: Maybe DhtConfig,
    publish :: Map Text Group,
    peers :: Map Text Request
  }
  deriving (Generic, FromJSON)

transport6 :: Config -> AddrRange IPv6
transport6 cfg = Transport.network cfg.ipv6Prefix

runtime :: FilePath
runtime = "/run/idr-connectivity"

device :: String
device = "idr-connect"

-- NAT mappings, leases and unanswered challenges age during suspend.
bootTime :: IO Double
bootTime = (/ 1e9) . fromIntegral . toNanoSecs <$> getTime Boottime

ipAddress :: String -> Maybe IP
ipAddress s = do
  guard (isIPv4address s || isIPv6address s)
  readMaybe s

data Contact = Contact {address :: IP, port :: Word16} deriving (Eq, Ord, Show)

instance ToJSON Contact where
  toJSON c = object ["address" .= show c.address, "port" .= c.port]

instance FromJSON Contact where
  parseJSON = withObject "UDP endpoint" $ \o -> do
    host <- o .: "address"
    p <- o .: "port"
    parseContact host p

parseContact :: String -> Word16 -> Parser Contact
parseContact host p = do
  ip <- maybe (fail "Invalid IP literal") pure (ipAddress host)
  unless (p > 0) (fail "Invalid UDP port")
  pure (Contact ip p)

socketAddress :: Contact -> SockAddr
socketAddress (Contact (IPv4 ip) p) = SockAddrInet (fromIntegral p) (toHostAddress ip)
socketAddress (Contact (IPv6 ip) p) = SockAddrInet6 (fromIntegral p) 0 (toHostAddress6 ip) 0

contact :: SockAddr -> Maybe Contact
contact (SockAddrInet p ip) = Just (Contact (IPv4 $ fromHostAddress ip) (fromIntegral p))
contact (SockAddrInet6 p _ ip _) = Just (Contact (IPv6 $ fromHostAddress6 ip) (fromIntegral p))
contact _ = Nothing

isV6 :: IP -> Bool
isV6 IPv6 {} = True
isV6 _ = False

-- Individual machines also exclude their own transport networks when
-- choosing which of a peer's advertised addresses to use.
usable :: IP -> Bool
usable (IPv4 ip) = case fromIPv4 ip of
  a : b : _ -> a > 0 && a < 224 && a /= 127 && (a, b) /= (169, 254)
  _ -> False
usable (IPv6 ip) = case fromIPv6 ip of
  a : _ -> a >= 0x2000 && a < 0xfe80
  _ -> False

-- The public key lives for the life of this installation, independently
-- of the name of the machine and of the credentials of its workloads.
newtype Identity = Identity ByteString deriving (Eq, Ord)

instance Show Identity where
  show = T.unpack . identityText

identityText :: Identity -> Text
identityText (Identity bytes) = TE.decodeUtf8 (Hex.encode bytes)

instance FromJSON Identity where
  parseJSON = withText "machine public key" $ \s -> do
    bytes <- either fail pure (Hex.decode (TE.encodeUtf8 s))
    unless (B.length bytes == 32) (fail "Expected a 32-byte machine identity")
    pure (Identity bytes)

instance ToJSON Identity where
  toJSON = String . identityText

-- Machines with the same prefix agree on the IPv6 alias. IPv4 aliases
-- are local to the receiver, who can resolve collisions independently.
alias6 :: Config -> Identity -> IP
alias6 cfg (Identity bytes) = IPv6 (Transport.aliasIn (transport6 cfg) bytes)

data Pair = Pair {ipv4 :: IP, ipv6 :: IP} deriving (Eq, Ord, Show)

alias :: Pair -> IP -> IP
alias pair ip = if isV6 ip then pair.ipv6 else pair.ipv4

data Kind = Local | Mapped | Relayed deriving (Eq, Ord, Show, Generic, FromJSON, ToJSON)

data Candidate = Candidate {kind :: Kind, destination :: Contact} deriving (Eq, Ord, Show, Generic, FromJSON, ToJSON)

-- A routing hint, never an address or a credential. The first byte
-- versions the extension in both the DHT padding and broker replies.
newtype RelayId = RelayId ByteString deriving (Eq, Ord, Show)

relayIdFrom :: ByteString -> Maybe RelayId
relayIdFrom bytes = do
  guard (B.length bytes == 8 && B.head bytes == 1)
  pure (RelayId bytes)

instance ToJSON RelayId where
  toJSON (RelayId bytes) = String (TE.decodeUtf8 (Hex.encode bytes))

instance FromJSON RelayId where
  parseJSON = withText "relay identifier" $ \s ->
    maybe (fail "Invalid relay identifier") pure (either (const Nothing) relayIdFrom (Hex.decode (TE.encodeUtf8 s)))

candidateLimit :: Int
candidateLimit = 12

-- One bounded pass of alternative STUN servers per new failure.
mappingWindow :: Double
mappingWindow = 120

tryMapping :: Double -> Double -> Bool
tryMapping now since = now - since >= 2 && now - since < mappingWindow

data Advert = Advert
  { identity :: Identity,
    candidates :: [Candidate],
    relayBudget :: Maybe Int,
    relayId :: Maybe RelayId
  }
  deriving (Eq, Ord, Show, Generic)

instance ToJSON Advert where
  toJSON a = object (["version" .= (1 :: Int), "identity" .= a.identity, "candidates" .= a.candidates, "relayBudget" .= a.relayBudget] ++ ["relayId" .= hint | Just hint <- [a.relayId]])

versioned :: Object -> Parser ()
versioned o = do
  v <- o .: "version"
  unless (v == (1 :: Int)) (fail "Unsupported connectivity version")

instance FromJSON Advert where
  parseJSON = withObject "machine advertisement" $ \o -> do
    versioned o
    ident <- o .: "identity"
    cs <- o .: "candidates"
    budget <- o .:? "relayBudget"
    hint <- o .:? "relayId"
    parseAdvert ident cs budget hint

parseAdvert :: Identity -> [Candidate] -> Maybe Int -> Maybe RelayId -> Parser Advert
parseAdvert ident cs budget hint = do
  unless (length cs <= candidateLimit && all (usable . (.destination.address)) cs) (fail "Invalid machine candidates")
  unless (all (\n -> n >= 1280 && n <= 65535) budget) (fail "Invalid relay packet budget")
  pure (Advert ident cs budget (if any ((== Relayed) . (.kind)) cs then hint else Nothing))

-- The WireGuard peers of one workload on one machine.
data Service = Service {transport :: Advert, ports :: [Word16], localPort :: Word16, present :: Bool} deriving (Eq, Ord, Show)

instance FromJSON Service where
  parseJSON = withObject "authorized UDP service" $ \o ->
    Service <$> o .: "transport" <*> ports o <*> o .: "localPort" <*> o .:? "present" .!= True
    where
      -- An agent from before this field left one entry per port. Its file
      -- lasts until its successor has read etcd.
      ports o = o .: "ports" <|> (pure <$> o .: "port")

-- Relay addresses can repeat across servers and after reconnects.
-- The local allocation is part of the path that answered the challenge.
newtype Lease = Lease Int deriving (Eq, Ord, Show)

-- A direct path remembers the control socket separately from the service
-- ports. Its verified return address can belong to the peer's NAT.
data Path = Direct Contact | Punched Contact | Relay Lease Contact deriving (Eq, Ord, Show)

-- Keep transport state separate from the allowed ports. Overlapping
-- credentials for a machine never grant ports on other machines.
data Route = Route
  { identity :: Identity,
    aliases :: Pair,
    path :: Path,
    confirmed :: Bool,
    source :: Maybe IP,
    verified :: Set IP,
    physical :: Contact,
    overhead :: Int,
    maxPathMTU :: Int,
    setupPorts :: Set Word16,
    ports :: [Ports],
    listeners :: [Ports]
  }
  deriving (Eq, Ord, Show)

selected :: Route -> IP
selected r = alias r.aliases r.physical.address

instance ToJSON Route where
  toJSON r =
    object
      [ "ipv4" .= show r.aliases.ipv4,
        "ipv6" .= show r.aliases.ipv6,
        "selected" .= show (selected r),
        "physical" .= show r.physical.address,
        "port" .= (case r.path of Direct _ -> Nothing; _ -> Just r.physical.port),
        "overhead" .= r.overhead,
        "maxPathMTU" .= r.maxPathMTU
      ]

allows :: [Ports] -> Word16 -> Bool
allows ranges port = port /= 0 && any (\p -> p.from <= port && port <= p.to) ranges

-- The four byte tag is two network-order UDP ports.
portsOf :: ByteString -> Maybe (Word16, Word16)
portsOf bytes = do
  guard (B.length bytes >= 4)
  let at i = (fromIntegral (B.index bytes i) `shiftL` 8) .|. fromIntegral (B.index bytes (i + 1))
  pure (at 0, at 2)
