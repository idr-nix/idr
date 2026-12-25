{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.PeerData
  ( Settings (settingsId, settingsPrefix, settingsPeers, settingsNames, settingsLinks),
    Link (..),
    validName,
    declaredPeers,
    PeerDeclaration,
    pskPath,
    module IDR.Mesh.Identity,
    module IDR.Mesh.PublicKey,
    retirementKey,
    Advert (..),
    usableKeys,
    Peer (..),
    peerSlot,
    advertFor,
    Retirement (..),
    Snapshot (..),
    SharedValue (..),
    validSharedName,
    sharedKey,
    leaseKey,
    parseRegistration,
    parseSnapshot,
    parseScopedSnapshot,
    peerRetired,
    initiates,
    precedes,
    unique,
  )
where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Mesh.Etcd.Types (ClusterId, Revision)
import IDR.Mesh.IP (maxPublicAddresses, parseIP)
import IDR.Mesh.Identity
import IDR.Mesh.PSK.Secret (PskHash)
import IDR.Mesh.PublicKey
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Transport (Transport)
import System.FilePath (isAbsolute)

retirementKey :: MeshPrefix -> ServiceId -> InstanceId -> PublicKey -> Text
retirementKey prefix service ident key =
  servicePrefix prefix service <> "retirements/" <> instanceIdText ident <> "/" <> publicKeyHex key

-- A value that a service shares with its peers through etcd. It has no lease,
-- so it outlives the instances that wrote it.
sharedKey :: MeshPrefix -> ServiceId -> Text -> Text
sharedKey prefix service name = servicePrefix prefix service <> "shared/" <> name

-- A lease that one instance of the service holds at a time, attached to its
-- registration's etcd lease.
leaseKey :: MeshPrefix -> ServiceId -> Text -> Text
leaseKey prefix service name = servicePrefix prefix service <> "leases/" <> name

-- Lowercase letters, digits and -, starting with a letter or digit.
validSharedName :: Text -> Bool
validSharedName name =
  not (T.null name) && T.length name <= 63 && T.all allowed name && T.head name /= '-'
  where
    allowed c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'

-- A shared value as etcd holds it, with the revision that last changed it.
data SharedValue = SharedValue {sharedValue :: Value, sharedRevision :: Revision}
  deriving (Eq, Show)

data Settings = Settings
  { settingsId :: ServiceId,
    -- The prefix of the mesh the service registers in.
    settingsPrefix :: MeshPrefix,
    settingsPeers :: Map ServiceId PeerDeclaration,
    -- The names this workload resolves to each peer service's instances.
    settingsNames :: Map ServiceId [Text],
    -- The linked peer services on this machine, in this mesh or others,
    -- which links reach at their local instance.
    settingsLinks :: Map ServiceId Link
  }

data Link = Link
  { linkPrefix :: MeshPrefix,
    linkNames :: [Text],
    -- The linked workload, and the peer services this one forwards for it.
    linkWorkload :: Maybe String,
    linkForwards :: [ServiceId]
  }

instance FromJSON Settings where
  parseJSON = withObject "mesh service settings" $ \o -> do
    links <- o .:? "links" .!= Map.empty :: Parser (Map ServiceId Value)
    Settings
      <$> o .: "id"
      <*> o .: "ipv6Prefix"
      <*> declaredPeers o
      <*> declaredNames o
      <*> traverse linked links
    where
      linked = withObject "mesh link declaration" $ \l ->
        Link
          <$> l .: "ipv6Prefix"
          <*> (filter validName <$> l .:? "names" .!= [])
          <*> l .:? "workload"
          <*> l .:? "forwards" .!= []

-- Malformed names are left out, without affecting the peer.
declaredNames :: Object -> Parser (Map ServiceId [Text])
declaredNames o = Map.map names <$> (o .: "peers" :: Parser (Map ServiceId Value))
  where
    names = filter validName . fromMaybe [] . parseMaybe (withObject "mesh peer declaration" (\p -> p .:? "names" .!= []))

declaredPeers :: Object -> Parser (Map ServiceId PeerDeclaration)
declaredPeers o = o .: "peers"

-- A peer declaration still revokes the peer when its credential is unusable.
newtype PeerDeclaration = PeerDeclaration (Either String FilePath)

instance FromJSON PeerDeclaration where
  parseJSON value =
    pure . PeerDeclaration $ parseEither (withObject "mesh peer declaration" credential) value
    where
      credential o = do
        path <- o .: "psk"
        unless (isAbsolute path) $ fail "Expected an absolute mesh PSK path"
        pure path

pskPath :: (MonadFail m) => PeerDeclaration -> m FilePath
pskPath (PeerDeclaration path) = either fail pure path

-- The PSK an end wants for a peer service, and older keys it can still use
-- while a rotation is one-sided.
data Advert = Advert {wanted :: PskHash, held :: Set PskHash}
  deriving (Eq, Show)

instance ToJSON Advert where
  toJSON a = object (("pskHash" .= wanted a) : ["held" .= held a | not (Set.null (held a))])

instance FromJSON Advert where
  parseJSON = withObject "mesh PSK advert" $ \o ->
    Advert <$> o .: "pskHash" <*> o .:? "held" .!= Set.empty

usableKeys :: Advert -> Set PskHash
usableKeys a = Set.insert (wanted a) (held a)

data Peer = Peer
  { peerServiceId :: ServiceId,
    peerInstanceId :: InstanceId,
    peerInstanceName :: Maybe InstanceName,
    peerAddress :: Text,
    peerPublicKey :: PublicKey,
    peerAddresses :: [Text],
    peerPort, peerHealthPort :: Int,
    peerAdverts :: Map ServiceId Advert,
    peerRevision :: Revision,
    peerPresent :: Bool,
    -- By "<service id>/<name>" of a shared value, the SHA-256 fingerprints of
    -- the certificates in it that the instance relies on.
    peerReports :: Map Text (Set Text),
    -- The instance's relative capacity, for peers that balance load.
    peerWeight :: Int,
    peerHealthChecked :: Bool,
    peerReadiness :: R.Readiness,
    -- Of the machine that the instance runs on.
    peerTransport :: Maybe Transport
  }
  deriving (Eq, Show)

-- A lowercase domain name outside the mesh's own, whose first label may be
-- the wildcard *.
validName :: Text -> Bool
validName name =
  T.length name <= 253 && length labels >= 2 && all label labels && last labels /= "mesh"
  where
    labels = T.splitOn "." (fromMaybe name (T.stripPrefix "*." name))
    label l = not (T.null l) && T.length l <= 63 && T.all allowed l && T.head l /= '-' && T.last l /= '-'
    allowed c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'

-- The registration slot a peer occupies.
peerSlot :: Peer -> (ServiceId, InstanceId)
peerSlot p = (peerServiceId p, peerInstanceId p)

-- A registration's advert for a peer service grants that service.
advertFor :: ServiceId -> Peer -> Maybe Advert
advertFor service = Map.lookup service . peerAdverts

instance ToJSON Peer where
  toJSON p =
    object $
      [ "serviceId" .= peerServiceId p,
        "instanceId" .= peerInstanceId p,
        "instanceName" .= peerInstanceName p,
        "address" .= peerAddress p,
        "publicKey" .= peerPublicKey p,
        "publicAddresses" .= peerAddresses p,
        "port" .= peerPort p,
        "healthPort" .= peerHealthPort p,
        "peers" .= peerAdverts p,
        "registrationRevision" .= peerRevision p,
        "registrationPresent" .= peerPresent p,
        "reports" .= peerReports p,
        "weight" .= peerWeight p,
        "healthChecked" .= peerHealthChecked p,
        "readiness" .= peerReadiness p
      ]
        ++ ["transport" .= t | Just t <- [peerTransport p]]

data Retirement = Retirement
  { retirementServiceId :: ServiceId,
    retirementInstanceId :: InstanceId,
    retirementAddress :: Text,
    retirementPublicKey :: PublicKey,
    retirementRevision :: Revision
  }
  deriving (Eq, Show)

instance ToJSON Retirement where
  toJSON r =
    object
      [ "serviceId" .= retirementServiceId r,
        "instanceId" .= retirementInstanceId r,
        "address" .= retirementAddress r,
        "publicKey" .= retirementPublicKey r,
        "revision" .= retirementRevision r
      ]

-- The snapshot also keeps this workload's own registration as published, so
-- both ends of a connection decide from etcd state at one revision.
data Snapshot = Snapshot
  { snapCluster :: ClusterId,
    snapRevision :: Revision,
    snapSelf :: Maybe Peer,
    snapPeers :: [Peer],
    snapRetirements :: [Retirement],
    -- The shared values this workload follows, of its own service and its peers.
    snapShared :: Map (ServiceId, Text) SharedValue,
    -- The watched services that etcd did not let the agent read, whose
    -- shared values may be missing.
    snapUnread :: Set ServiceId,
    -- By name of each value the workload's service shares, the certificates
    -- that every instance reporting on it relies on: of the service and of
    -- its peers. Unknown, and left out, while a service cannot be read. Not
    -- cached.
    snapRelied :: Map Text (Set Text),
    -- By name of each value the workload's service shares, the instances, as
    -- "<service id>/<instance id>", whose report on it lacks its first
    -- certificate, which the service wants every instance to rely on. Unknown
    -- like snapRelied. Saved for the status only.
    snapHoldouts :: Map Text [Text],
    -- Among the holdouts, those whose report has none of the value's
    -- certificates. Saved for the status only.
    snapUnlisted :: Map Text [Text]
  }
  deriving (Eq, Show)

-- Each grant needs a valid service ID and advert. A malformed grant revokes
-- that link while other peers continue to reconcile.
remoteAdverts :: Object -> Map ServiceId Advert
remoteAdverts o = case KM.lookup "peers" o of
  Just (Object entries) ->
    Map.fromList
      [ (service, advert)
      | (key, declaration) <- KM.toList entries,
        Right service <- [parseServiceId (Key.toText key)],
        Just advert <- [parseMaybe parseJSON declaration]
      ]
  _ -> Map.empty

parsePeer :: ServiceId -> InstanceId -> Text -> Revision -> Bool -> Object -> Parser Peer
parsePeer service ident address revision present o = do
  key <- o .: "publicKey"
  addresses <- o .: "publicAddresses" >>= traverse ipLiteral
  unless (length addresses <= maxPublicAddresses && unique addresses) $
    fail "Too many or duplicate public addresses in mesh peer registration"
  port <- o .: "port"
  health <- o .: "healthPort"
  unless (all (\n -> 1 <= n && n <= 65535) [port, health] && port /= health) $
    fail "Invalid mesh WireGuard or health port"
  -- Malformed reports count as none.
  let reports = maybe Map.empty (Map.map Set.fromList) (parseMaybe (.: "reports") o :: Maybe (Map Text [Text]))
      -- Registrations of older agents, and malformed weights, weigh 1.
      weight = case parseMaybe (.: "weight") o of
        Just w | w >= 1 && w <= 10000 -> w
        _ -> 1
      -- With a malformed transport the peer is reached directly.
      machine = parseMaybe (.: "transport") o
  checked <- o .:? "healthChecked" .!= False
  status <- o .:? "readiness" .!= if checked then R.unknown else R.ready
  label <- o .:? "instanceName"
  pure (Peer service ident label address key addresses port health (remoteAdverts o) revision present reports weight checked status machine)
  where
    ipLiteral value = case parseIP (T.unpack value) of
      Just ip -> pure (T.pack (show ip))
      Nothing -> fail "Mesh peer public addresses must be IP literals"

parseRegistration :: MeshPrefix -> ServiceId -> InstanceId -> Revision -> Value -> Parser Peer
parseRegistration prefix service ident revision =
  withObject "mesh registration" (parsePeer service ident address revision True)
  where
    address = meshAddress prefix service ident

parseSnapshot :: MeshPrefix -> Value -> Parser Snapshot
parseSnapshot prefix = withObject "mesh peer snapshot" $ \o -> do
  cluster <- o .: "clusterId"
  revision <- o .: "revision"
  self <- o .:? "self" >>= traverse (cachedPeer revision)
  peers <- o .: "peers" >>= traverse (cachedPeer revision)
  unless (unique (map peerPublicKey peers) && unique (map peerAddress peers)) $
    fail "Duplicate public key or address in mesh peer snapshot"
  markers <- o .: "retirements" >>= traverse (cachedRetirement revision)
  shared <- o .:? "shared" .!= [] >>= traverse (cachedShared revision)
  unread <- o .:? "unread" .!= []
  unless (unique (map fst shared)) $
    fail "Duplicate mesh shared value"
  let markerIdentity r = (retirementServiceId r, retirementInstanceId r, retirementPublicKey r)
  unless (unique (map markerIdentity markers)) $
    fail "Duplicate mesh retirement identity"
  pure (Snapshot cluster revision self peers markers (Map.fromList shared) (Set.fromList unread) Map.empty Map.empty Map.empty)
  where
    identity o = do
      service <- o .: "serviceId"
      ident <- o .: "instanceId"
      address <- o .: "address"
      unless (address == meshAddress prefix service ident) $
        fail "Cached mesh address does not match its identity"
      pure (service, ident, address)
    observedAt revision field o = do
      observed <- o .: field
      unless (observed <= revision) $ fail "Cached entry is newer than its snapshot"
      pure observed
    cachedPeer revision = withObject "cached mesh peer" $ \o -> do
      (service, ident, address) <- identity o
      observed <- observedAt revision "registrationRevision" o
      present <- o .: "registrationPresent"
      parsePeer service ident address observed present o
    cachedRetirement revision = withObject "cached mesh retirement" $ \o -> do
      (service, ident, address) <- identity o
      Retirement service ident address <$> o .: "publicKey" <*> observedAt revision "revision" o
    cachedShared revision = withObject "cached mesh shared value" $ \o -> do
      service <- o .: "serviceId"
      name <- o .: "name"
      unless (validSharedName name) $ fail "Invalid mesh shared value name"
      shared <- SharedValue <$> o .: "value" <*> observedAt revision "revision" o
      pure ((service, name), shared)

parseScopedSnapshot :: MeshPrefix -> PublicKey -> Value -> Parser (Maybe Snapshot)
parseScopedSnapshot prefix ownKey = withObject "mesh peer snapshot" $ \o -> do
  cachePrefix <- o .: "ipv6Prefix"
  cacheKey <- o .: "ownPublicKey"
  if cachePrefix == prefix && cacheKey == ownKey
    then do
      snapshot <- parseSnapshot prefix (Object o)
      unless (all ((== ownKey) . peerPublicKey) (snapSelf snapshot)) $
        fail "Cached own registration has another key"
      pure (Just snapshot)
    else pure Nothing

unique :: (Ord a) => [a] -> Bool
unique xs = length xs == Set.size (Set.fromList xs)

peerRetired :: [Retirement] -> Peer -> Bool
peerRetired markers p = any applies markers
  where
    applies r =
      retirementServiceId r == peerServiceId p
        && retirementInstanceId r == peerInstanceId p
        && retirementPublicKey r == peerPublicKey p
        && peerRevision p <= retirementRevision r

-- A host without advertised addresses cannot receive the first handshake, so it
-- initiates; otherwise the lower key does. A peer without addresses cannot be
-- reached first.
initiates :: Bool -> PublicKey -> Peer -> Bool
initiates acceptsInbound own peer =
  not (null (peerAddresses peer))
    && (not acceptsInbound || precedes own peer)

-- Where both ends can reach each other first, the lower key initiates.
precedes :: PublicKey -> Peer -> Bool
precedes own peer = publicKeyBytes own < publicKeyBytes (peerPublicKey peer)
