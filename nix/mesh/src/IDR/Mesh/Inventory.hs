{-# LANGUAGE DisambiguateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}

-- The host's enabled mesh services, keyed by their systemd unit names.
module IDR.Mesh.Inventory
  ( Inventory (..),
    Service (..),
    Singleton (..),
    inventoryFile,
    readInventory,
    settingsFile,
  )
where

import Control.Monad (unless)
import Data.Aeson
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Mesh.Common (readJson)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.PeerData (MeshPrefix, ServiceId, lowerHex)
import System.FilePath ((<.>), (</>))

newtype Inventory = Inventory {services :: Map FilePath Service}
  deriving (Generic)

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
    singleton :: Maybe Singleton,
    healthChecked :: Bool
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
      <*> o .:? "singleton"
      <*> o .:? "healthChecked" .!= False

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
  parseJSON value = do
    inventory <- genericParseJSON defaultOptions value
    either fail (const (pure inventory)) (traverse NS.parseService (Map.keys (services inventory)))

inventoryFile :: FilePath
inventoryFile = "/etc/idr-mesh/services.json"

readInventory :: IO Inventory
readInventory = readJson inventoryFile

-- A workload's ID and declared peers, with the paths of their PSKs.
settingsFile :: String -> FilePath
settingsFile name = "/etc/idr-mesh/settings" </> name <.> "json"
