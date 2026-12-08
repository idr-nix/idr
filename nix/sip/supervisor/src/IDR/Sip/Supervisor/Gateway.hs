-- gateway.json: the parties that the supervisor turns into Kamailio's tables,
-- and the gateway's settings.
module IDR.Sip.Supervisor.Gateway
  ( Gateway (..),
    App (..),
    Check (..),
    Trunk (..),
    Set (..),
    Client (..),
    Authentication (..),
    Credentials (..),
    Oidc (..),
    Account (..),
    Listeners (..),
    listener,
    Tls (..),
    Certificate (..),
    Cdrs (..),
    Records (..),
    Kind (..),
    settings,
    scalar,
    passed,
  )
where

import Data.Aeson (FromJSON (..), Object, Value (..), eitherDecodeFileStrict', encode, withObject, (.!=), (.:), (.:?))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Scientific (floatingOrInteger)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.FilePath ((</>))

-- A value as Kamailio's tables take it.
scalar :: Value -> Maybe Text
scalar Null = Nothing
scalar (String text) = Just text
scalar (Number number) = Just . T.pack $ case floatingOrInteger number :: Either Double Integer of
  Right whole -> show whole
  Left fraction -> show fraction
scalar (Bool flag) = Just (if flag then "true" else "false")
scalar other = Just (TE.decodeUtf8 (BL.toStrict (encode other)))

-- A party's settings that go to the tables as they are, by their names,
-- which may lead into an object, as `codecs.both`.
passed :: Object -> [Text] -> [(Text, Maybe Text)]
passed raw names = [(last (T.splitOn "." name), at (T.splitOn "." name) (Object raw)) | name <- names]
  where
    at [] value = scalar value
    at (part : rest) (Object object) = KM.lookup (Key.fromText part) object >>= at rest
    at _ _ = Nothing

-- An HTTP check of an application's instances.
data Check = Check {healthPort :: Int, healthPath :: Text}

instance FromJSON Check where
  parseJSON = withObject "health" $ \o -> Check <$> o .: "port" <*> o .: "path"

data App = App
  { appRaw :: Object,
    appSet :: Text,
    prefix :: Text,
    appPort :: Int,
    appTransport :: Text,
    health :: Maybe Check,
    appAuthUser :: Maybe Text,
    appPassword :: Maybe FilePath
  }

instance FromJSON App where
  parseJSON = withObject "application" $ \o ->
    App o <$> o .: "set" <*> o .: "prefix" <*> o .: "port" <*> o .: "transport" <*> o .:? "health" <*> o .:? "authUser" <*> o .:? "password"

data Trunk = Trunk
  { trunkRaw :: Object,
    trunkApp :: Text,
    trunkName :: Text,
    trunkHost :: Text,
    trunkDomain :: Maybe Text,
    out :: Bool,
    checks :: Bool,
    outboundNumbers :: [Text],
    trunkAuthUser :: Maybe Text,
    trunkPassword :: Maybe FilePath
  }

instance FromJSON Trunk where
  parseJSON = withObject "trunk" $ \o ->
    Trunk o <$> o .: "app" <*> o .: "name" <*> o .: "host" <*> o .:? "domain" <*> ((== ("1" :: Text)) <$> o .: "out") <*> (flag <$> o .:? "checks") <*> o .:? "outboundNumbers" .!= [] <*> o .:? "authUser" <*> o .:? "password"
    where
      flag :: Maybe Text -> Bool
      flag = (== Just "1")

-- The trunks that share their sources: an address group and its numbers.
data Set = Set
  { sources :: [Text],
    setHost :: Maybe Text,
    open :: Bool,
    provider :: Maybe Text,
    srv :: [Text],
    calledNumber :: Maybe Text,
    inbound :: [Text],
    numbers :: Map Text Text
  }

instance FromJSON Set where
  parseJSON = withObject "set" $ \o ->
    Set <$> o .: "sources" <*> o .:? "host" <*> o .: "open" <*> o .:? "provider" <*> o .: "srv" <*> (fmap scalar' (o .:? "calledNumber")) <*> o .: "inbound" <*> o .: "numbers"
    where
      scalar' :: Maybe Value -> Maybe Text
      scalar' = (>>= scalar)

data Credentials = Credentials {hashed :: Bool, credentialNumbers :: [Text], text :: Maybe Text, secret :: Maybe FilePath}

instance FromJSON Credentials where
  parseJSON = withObject "credentials" $ \o -> Credentials <$> o .: "hashed" <*> o .:? "numbers" .!= [] <*> o .:? "text" <*> o .:? "secret"

data Oidc = Oidc {issuer :: Text, audience :: Text, userClaim :: Text}

instance FromJSON Oidc where
  parseJSON = withObject "oidc" $ \o -> Oidc <$> o .: "issuer" <*> o .: "audience" <*> o .: "userClaim"

data Authentication = Authentication {authRealm :: Text, authUsers :: Map Text Credentials, oidc :: Maybe Oidc}

instance FromJSON Authentication where
  parseJSON = withObject "authentication" $ \o -> Authentication <$> o .: "realm" <*> o .:? "users" .!= mempty <*> o .:? "oidc"

data Client = Client
  { clientRaw :: Object,
    clientApp :: Text,
    clientDomain :: Text,
    users :: [Text],
    registration :: Bool,
    authentication :: Maybe Authentication
  }

instance FromJSON Client where
  parseJSON = withObject "client" $ \o ->
    Client o <$> o .: "app" <*> o .: "domain" <*> o .:? "users" .!= [] <*> o .:? "registration" .!= False <*> o .:? "authentication"

-- A provider account that the gateway registers.
data Account = Account
  { host :: Text,
    port :: Maybe Int,
    transport :: Text,
    user :: Text,
    authUser :: Maybe Text,
    realm :: Maybe Text,
    expires :: Int,
    domain :: Text,
    accountSrv :: Text,
    password :: Maybe FilePath,
    accountSet :: Maybe Text
  }

instance FromJSON Account where
  parseJSON = withObject "registration" $ \o ->
    Account <$> o .: "host" <*> o .:? "port" <*> o .: "transport" <*> o .: "user" <*> o .:? "authUser" <*> o .:? "realm" <*> o .: "expires" <*> o .: "domain" <*> o .: "srv" <*> o .:? "password" <*> o .:? "set"

-- The gateway's public port of each transport that a party uses.
data Listeners = Listeners {udp :: Maybe Int, tcp :: Maybe Int, tls' :: Maybe Int, wss :: Maybe Int}

instance FromJSON Listeners where
  parseJSON = withObject "listeners" $ \o -> Listeners <$> o .:? "udp" <*> o .:? "tcp" <*> o .:? "tls" <*> o .:? "wss"

listener :: Listeners -> Text -> Maybe Int
listener of' = \case
  "udp" -> udp of'
  "tcp" -> tcp of'
  "tls" -> tls' of'
  "wss" -> wss of'
  _ -> Nothing

data Certificate = Certificate {path :: FilePath, domains :: [Text]}

instance FromJSON Certificate where
  parseJSON = withObject "certificate" $ \o -> Certificate <$> o .: "path" <*> o .: "domains"

data Tls = Tls {certificates :: [Certificate], meshTls :: Bool, tlsClients :: Map Text (Map Text Text), tlsServers :: Map Text (Map Text Text)}

instance FromJSON Tls where
  parseJSON = withObject "tls" $ \o -> Tls <$> o .: "certificates" <*> o .: "mesh" <*> o .: "clients" <*> o .: "servers"

data Cdrs = Cdrs {rotation :: Int, cdrsDirectory :: FilePath}

instance FromJSON Cdrs where
  parseJSON = withObject "cdrs" $ \o -> Cdrs <$> o .: "rotation" <*> o .: "directory"

data Kind = Kind {kindName :: Text, kindDirectory :: FilePath, minAge :: Integer, upload :: Bool}

instance FromJSON Kind where
  parseJSON = withObject "kind of records" $ \o -> Kind <$> o .: "name" <*> o .: "directory" <*> o .: "minAge" <*> o .: "upload"

data Records = Records {keepFreePercent :: Integer, kinds :: [Kind]}

instance FromJSON Records where
  parseJSON = withObject "records" $ \o -> Records <$> o .: "keepFree" <*> o .: "kinds"

data Gateway = Gateway
  { apps :: Map Text App,
    trunks :: Map Text Trunk,
    sets :: Map Text Set,
    clients :: Map Text Client,
    registrations :: Map Text Account,
    listeners :: Listeners,
    privateAddresses :: [Text],
    origins :: [Text],
    tls :: Tls,
    kamailioPorts :: Int,
    meshPrefix :: Text,
    gatewayId :: Text,
    replicas :: Bool,
    recovery :: Bool,
    drainLimit :: Maybe Integer,
    emergencyNumbers :: [Text],
    cdrs :: Maybe Cdrs,
    captures :: Maybe FilePath,
    records :: Records
  }

instance FromJSON Gateway where
  parseJSON = withObject "gateway" $ \o ->
    Gateway
      <$> o .: "apps"
      <*> o .: "trunks"
      <*> o .: "sets"
      <*> o .: "clients"
      <*> o .: "registrations"
      <*> o .: "listeners"
      <*> o .:? "privateAddresses" .!= []
      <*> o .: "origins"
      <*> o .: "tls"
      <*> (o .: "kamailioPorts" >>= (.: "from"))
      <*> o .: "meshPrefix"
      <*> o .: "id"
      <*> o .: "replicas"
      <*> o .:? "recovery" .!= False
      <*> o .:? "drainLimit"
      <*> o .: "emergencyNumbers"
      <*> o .:? "cdrs"
      <*> (o .:? "captures" >>= traverse directory)
      <*> o .: "records"
    where
      directory :: Object -> Parser FilePath
      directory = (.: "directory")

settings :: FilePath -> IO Gateway
settings directory = eitherDecodeFileStrict' (directory </> "gateway.json") >>= either (fail . ("gateway.json: " ++)) pure
