{-# LANGUAGE DisambiguateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}

-- The host's enabled mesh services, keyed by their systemd unit names.
module IDR.Mesh.Inventory
  ( Inventory (..),
    Service (..),
    Template (..),
    lookupService,
    Availability (..),
    Limit (..),
    Singleton (..),
    inventoryFile,
    readInventory,
    cachedReader,
    resolveName,
    activeService,
    generateName,
    settingsFile,
  )
where

import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Monad (unless)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as Text
import GHC.Generics (Generic)
import IDR.Common.State (Held (..), readHeld)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common (atomicWriteWithMode, decodeJson, durableWrite, encodeState, readJson, readSaved)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.PeerData (InstanceName, MeshPrefix, ServiceId, lowerHex)
import System.FilePath ((<.>), (</>))
import Text.Read (readMaybe)

data Limit = Count Integer | Percentage Integer deriving (Eq, Show)

data Availability = AtLeast Limit | AtMostUnavailable Limit deriving (Eq, Show)

instance FromJSON Limit where
  parseJSON (String text)
    | Just digits <- T.stripSuffix "%" text,
      Just n <- readMaybe (T.unpack digits),
      n >= 0 && n <= 100 =
        pure (Percentage n)
    | otherwise = fail "Expected a percentage from 0% to 100%"
  parseJSON value = do
    n <- parseJSON value
    unless (n >= 0) (fail "Expected a non-negative replica count")
    pure (Count n)

instance ToJSON Limit where
  toJSON (Count n) = toJSON n
  toJSON (Percentage n) = String (T.pack (show n) <> "%")

instance ToJSON Availability where
  toJSON (AtLeast value) = object ["minReady" .= value]
  toJSON (AtMostUnavailable value) = object ["maxUnavailable" .= value]

instance FromJSON Availability where
  parseJSON = withObject "restart budget" $ \o -> do
    limits <- (,) <$> o .:? "minReady" <*> o .:? "maxUnavailable"
    case limits of
      (Just n, Nothing) -> pure (AtLeast n)
      (Nothing, Just n) -> pure (AtMostUnavailable n)
      _ -> fail "Expected exactly one restart limit"

data Inventory = Inventory
  { services :: Map FilePath Service,
    templates :: Map String Template,
    -- The first and the last port for WireGuard.
    transportPorts :: Maybe (Int, Int)
  }

data Template = Template {policy :: Service, pool :: Text, detailedMetrics :: Bool}

instance FromJSON Template where
  parseJSON value =
    withObject
      "mesh template"
      ( \o ->
          Template <$> parseJSON value <*> o .: "pool" <*> o .: "detailedMetrics"
      )
      value

lookupService :: String -> Inventory -> Maybe Service
lookupService name inventory = case A.slot name of
  Nothing -> Map.lookup name (services inventory)
  Just (_, t) -> policy <$> Map.lookup (A.templateName t) (templates inventory)

-- A service, the prefix of the mesh it registers in, its declared peer
-- services in that mesh, how many instances of each it uses at most, the
-- values it shares, the peer values whose certificates it trusts, the peer
-- values it reads, whether it is reloaded when a value it sees changes, its
-- instances' relative capacity, and the leases one of them holds at a time.
data Service = Service
  { id :: ServiceId,
    ipv6Prefix :: MeshPrefix,
    peers :: Set.Set ServiceId,
    maxInstances :: Map ServiceId Int,
    shared :: [Text],
    trust :: Map ServiceId [Text],
    reading :: Map ServiceId [Text],
    reload :: Bool,
    weight :: Int,
    leases :: [Text],
    leaseChecks :: Map Text [String],
    singleton :: Maybe Singleton,
    healthChecked :: Bool,
    availability :: Availability,
    maxConcurrentRestarts :: Maybe Integer,
    instanceName :: Maybe InstanceName,
    generated :: Bool,
    initialInstance :: Maybe Text,
    -- The value of its service whose `aliases` name its instances further.
    aliases :: Maybe Text,
    dnsFallback :: Maybe (Text, Text),
    restartOnAddressChange :: [String]
  }
  deriving (Generic)

instance FromJSON Service where
  parseJSON = withObject "mesh service" $ \o ->
    Service
      <$> o .: "id"
      <*> o .: "ipv6Prefix"
      <*> o .: "peers"
      <*> o .:? "maxInstances" .!= Map.empty
      <*> o .:? "shared" .!= []
      <*> o .:? "trust" .!= Map.empty
      <*> o .:? "reads" .!= Map.empty
      <*> o .:? "reload" .!= False
      <*> o .:? "weight" .!= 1
      <*> o .:? "leases" .!= []
      <*> o .:? "leaseChecks" .!= Map.empty
      <*> o .:? "singleton"
      <*> o .:? "healthChecked" .!= False
      <*> o .:? "availability" .!= AtMostUnavailable (Count 1)
      <*> o .:? "maxConcurrentRestarts"
      <*> o .:? "instanceName"
      <*> o .:? "generated" .!= False
      <*> o .:? "initialInstance"
      <*> o .:? "aliases"
      <*> (o .:? "dnsFallback" >>= traverse (withObject "DNS fallback" $ \d -> (,) <$> d .: "value" <*> d .: "field"))
      <*> o .:? "restartOnAddressChange" .!= []

-- A single active replica, whose packet paths share a kernel-enforced
-- deadline. Host IKE/ESP fencing is present only on tunnel gateways.
data Singleton = Singleton
  { hostTable :: Maybe String,
    readyFile :: Maybe FilePath,
    readyMaxAgeSeconds :: Maybe Integer,
    healthTimeoutSeconds :: Integer,
    units :: [String]
  }
  deriving (Eq)

instance FromJSON Singleton where
  parseJSON = withObject "singleton mesh service" $ \o -> do
    table <- o .:? "hostTable"
    let valid t = maybe False (lowerHex 16 . T.pack) (stripPrefix "idr_singleton_" t)
    unless (all valid table) $ fail "Invalid singleton firewall table name"
    Singleton table <$> o .:? "readyFile" <*> o .:? "readyMaxAgeSeconds" <*> o .: "healthTimeoutSeconds" <*> o .: "units"

instance FromJSON Inventory where
  parseJSON = withObject "mesh inventory" $ \o -> do
    inventory <- Inventory <$> o .: "services" <*> o .:? "templates" .!= Map.empty <*> o .:? "transportPorts"
    _ <- either fail pure (traverse NS.parseService (Map.keys (services inventory)))
    _ <- either fail pure (traverse A.parseTemplate (Map.keys (templates inventory)))
    pure inventory

inventoryFile :: FilePath
inventoryFile = "/etc/idr-mesh/services.json"

readInventory :: IO Inventory
readInventory = readJson inventoryFile

-- Each workload must see a deployment immediately, but parsing the
-- entire inventory per workload would make a refresh quadratic.
cachedReader :: IO (IO Inventory)
cachedReader = do
  cache <- newMVar Nothing
  pure $ do
    bytes <- BS.readFile inventoryFile
    modifyMVar cache $ \previous -> case previous of
      Just (old, value) | old == bytes -> pure (previous, value)
      _ -> do
        value <- decodeJson inventoryFile bytes
        pure (Just (bytes, value), value)

-- A workload's ID and declared peers, with the paths of their PSKs.
settingsFile :: String -> FilePath
settingsFile name = "/etc/idr-mesh/settings" </> A.profile name <.> "json"

-- The namespace unit runs as root after the data mount. Its copy under
-- /run lets the unprivileged agent read the name without access to the disk.
nameFile :: String -> FilePath
nameFile unit = "/run/idr-mesh-names" </> unit </> "name.json"

generateName :: NS.Workload -> FilePath -> IO ()
generateName ns path = do
  stored <- readHeld 1 parseJSON path
  label <- case stored of
    Held n -> pure n
    Unusable reason -> fail (path ++ ": " ++ reason)
    Absent -> do
      uuid <- T.strip <$> Text.readFile "/proc/sys/kernel/random/uuid"
      n <- case fromJSON (String ("i-" <> uuid)) of
        Error reason -> fail reason
        Success n -> pure (n :: InstanceName)
      durableWrite (Just 0o600) path (encodeState 1 n)
      pure n
  atomicWriteWithMode 0o644 (nameFile (NS.serviceName ns)) (encodeState 1 label)

activeService :: String -> Service -> IO (Maybe Service)
activeService unit service@Service {id = serviceId}
  | Just _ <- A.slot unit = do
      active <- A.current unit
      pure $ case active of
        Just e | A.service e == serviceId && A.mesh e == ipv6Prefix service -> Just service {instanceName = A.label e}
        _ -> Nothing
  | otherwise = Just <$> resolveName unit service

resolveName :: String -> Service -> IO Service
resolveName unit service
  | generated service = do
      label <- readSaved 1 (nameFile unit)
      pure service {instanceName = label}
  | otherwise = pure service
