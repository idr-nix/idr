-- The gateway's settings, as the Nix module writes them to coturn.json.
module IDR.Coturn.Supervisor.Settings
  ( Gateway (..),
    Relay (..),
    Listeners (..),
    Setting (..),
    Database (..),
    RealmSecret (..),
    User (..),
    RealmOption (..),
    PeerRange (..),
    Origin (..),
    OauthKey (..),
    settings,
    secretNames,
  )
where

import Data.Aeson (FromJSON (..), withObject, withText, (.!=), (.:), (.:?))
import Data.Text (Text)
import IDR.Common.State (readJson)
import System.FilePath ((</>))

data Relay = Internet | Mesh | Private | Local deriving (Eq, Show)

instance FromJSON Relay where
  parseJSON = withText "relay" $ \case
    "internet" -> pure Internet
    "mesh" -> pure Mesh
    "private" -> pure Private
    "local" -> pure Local
    _ -> fail "no relay of the gateway"

-- The public ports of each kind of listener, which the switch sends to a
-- generation's own; nothing for one that the gateway does not have.
data Listeners = Listeners {udp :: Maybe Int, tcp :: Maybe Int, tls :: Maybe Int, dtls :: Maybe Int}

instance FromJSON Listeners where
  parseJSON = withObject "listeners" $ \o -> Listeners <$> o .:? "udp" <*> o .:? "tcp" <*> o .:? "tls" <*> o .:? "dtls"

-- A line of turnserver.conf: a flag, a value, or a secret by its name, as
-- its content or its path.
data Setting
  = Flag Text
  | Value Text Text
  | SecretText Text Text
  | SecretPath Text Text

instance FromJSON Setting where
  parseJSON = withObject "setting" $ \o -> do
    key <- o .: "key"
    value <- o .:? "value"
    secret <- o .:? "secret"
    secretFile <- o .:? "secretFile"
    pure $ case (value, secret, secretFile) of
      (Just found, _, _) -> Value key found
      (_, Just name, _) -> SecretText key name
      (_, _, Just name) -> SecretPath key name
      _ -> Flag key

data RealmSecret = RealmSecret {secretRealm :: Text, realmSecret :: Text}

data User = User {userRealm :: Text, userName :: Text, userSecret :: Text}

data RealmOption = RealmOption {optionRealm :: Text, optionName :: Text, optionValue :: Integer}

data PeerRange = PeerRange {rangeRealm :: Text, range :: Text}

data Origin = Origin {origin :: Text, originRealm :: Text}

data OauthKey = OauthKey {kid :: Text, keySecret :: Text, keyRealm :: Text, keyLifetime :: Integer, keyTimestamp :: Integer, algorithm :: Text}

-- The contents of the user database.
data Database = Database
  { secrets :: [RealmSecret],
    users :: [User],
    realmOptions :: [RealmOption],
    allowedPeerIps :: [PeerRange],
    deniedPeerIps :: [PeerRange],
    origins :: [Origin],
    oauthKeys :: [OauthKey]
  }

instance FromJSON Database where
  parseJSON = withObject "database" $ \o ->
    Database
      <$> (o .: "secrets" >>= mapM (withObject "secret" $ \s -> RealmSecret <$> s .: "realm" <*> s .: "secret"))
      <*> (o .: "users" >>= mapM (withObject "user" $ \u -> User <$> u .: "realm" <*> u .: "name" <*> u .: "secret"))
      <*> (o .: "realmOptions" >>= mapM (withObject "realm option" $ \r -> RealmOption <$> r .: "realm" <*> r .: "option" <*> r .: "value"))
      <*> (o .: "allowedPeerIps" >>= mapM peerRange)
      <*> (o .: "deniedPeerIps" >>= mapM peerRange)
      <*> (o .: "origins" >>= mapM (withObject "origin" $ \r -> Origin <$> r .: "origin" <*> r .: "realm"))
      <*> (o .: "oauthKeys" >>= mapM (withObject "oauth key" $ \k -> OauthKey <$> k .: "kid" <*> k .: "secret" <*> k .: "realm" <*> k .: "lifetime" <*> k .: "timestamp" <*> k .: "algorithm"))
    where
      peerRange = withObject "peer range" $ \r -> PeerRange <$> r .: "realm" <*> r .: "range"

data Gateway = Gateway
  { relay :: Relay,
    -- Whether the workload has a mesh address. Without one, clients arrive
    -- only at its local and private addresses.
    inMesh :: Bool,
    slotCount :: Int,
    drainLimit :: Maybe Integer,
    listeners :: Listeners,
    public :: Bool,
    privateAddresses :: [Text],
    privateListeners :: Bool,
    slotPorts :: Int,
    maxLifetime :: Int,
    cli :: Bool,
    prometheusPath :: Text,
    stunProbe :: Bool,
    lines' :: [Setting],
    files :: [FilePath],
    database :: Maybe Database,
    turnserver :: FilePath,
    schema :: FilePath,
    databaseFile :: FilePath,
    metricsFile :: FilePath,
    unit :: Text
  }

instance FromJSON Gateway where
  parseJSON = withObject "gateway" $ \o ->
    Gateway
      <$> o .: "relay"
      <*> o .:? "mesh" .!= True
      <*> o .: "slots"
      <*> o .:? "drainLimit"
      <*> o .: "listeners"
      <*> o .: "public"
      <*> o .:? "privateAddresses" .!= []
      <*> o .:? "privateListeners" .!= False
      <*> o .: "slotPorts"
      <*> o .: "maxLifetime"
      <*> o .: "cli"
      <*> o .: "prometheusPath"
      <*> o .: "stunProbe"
      <*> o .: "settings"
      <*> o .: "files"
      <*> o .:? "database"
      <*> o .: "turnserver"
      <*> o .: "schema"
      <*> o .: "databaseFile"
      <*> o .: "metricsFile"
      <*> o .: "unit"

-- The settings in the configuration directory, which a deployment replaces.
settings :: FilePath -> IO Gateway
settings from = readJson (from </> "coturn.json")

-- The names of the secrets that the configuration of generations refers
-- to, by their content or their path.
secretNames :: Gateway -> [Text]
secretNames gateway = [name | SecretText _ name <- lines' gateway] ++ [name | SecretPath _ name <- lines' gateway]
