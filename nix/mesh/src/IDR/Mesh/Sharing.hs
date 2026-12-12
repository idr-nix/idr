{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- Values that a service shares with its peers through etcd.
--
-- Each workload that shares or reads values, or trusts certificates in them,
-- has a directory below /var/lib/idr-mesh/shared, which netd keeps as root: the
-- values that the workload follows, its trust bundle, and the directory where
-- root proposes the values of the workload's service. The agent reads the
-- values from etcd for netd, and stores proposals in etcd.
module IDR.Mesh.Sharing
  ( Delivery (..),
    Delivered (..),
    sharedDirectory,
    unitDirectory,
    identityDirectory,
    valuesDirectory,
    freshFile,
    certsDirectory,
    trustDirectory,
    proposalsDirectory,
    reliedDirectory,
    peersDirectory,
    hostDirectory,
    leasesDirectory,
  )
where

import Data.Aeson (FromJSON, ToJSON, Value)
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Mesh.Etcd.Types (Revision)
import IDR.Mesh.Identity (MeshPrefix, ServiceId, meshPrefixText, serviceIdText)
import IDR.Mesh.PublicKey (PublicKey)
import System.FilePath ((</>))

-- The values that the agent read from etcd for a workload of the service with
-- this ID in this mesh: those of its own service, and of peers it reads or
-- trusts. netd writes those that the workload's configuration names. etcd did
-- not let the agent read the unread services, whose values netd keeps.
data Delivery = Delivery
  { deliveryPrefix :: MeshPrefix,
    deliveryService :: ServiceId,
    deliveryValues :: [Delivered],
    deliveryUnread :: [ServiceId],
    -- By name of each value of the service, the certificates in it that
    -- every reporting instance relies on, if known; see `reliedDirectory`.
    deliveryRelied :: Map Text [Text],
    -- The key of the workload's namespace when the values come from a read
    -- of etcd by the agent's convergence for that namespace, rather than
    -- from the snapshot it retained; see `freshFile`.
    deliveryFresh :: Maybe PublicKey
  }
  deriving (Generic)

instance ToJSON Delivery

instance FromJSON Delivery

data Delivered = Delivered
  { valueOwner :: ServiceId,
    valueName :: Text,
    valueRevision :: Revision,
    valueContent :: Value
  }
  deriving (Eq, Generic)

instance ToJSON Delivered

instance FromJSON Delivered

sharedDirectory :: FilePath
sharedDirectory = "/var/lib/idr-mesh/shared"

-- Readable by root and the agent's group only.
unitDirectory :: String -> FilePath
unitDirectory name = sharedDirectory </> name

-- The files of the workload's mesh and service ID, as
-- <prefix with dashes>-<service id>: nothing of another ID, as before the
-- workload's service changed, is read or proposed there.
identityDirectory :: String -> MeshPrefix -> ServiceId -> FilePath
identityDirectory name mesh own =
  unitDirectory name </> T.unpack (T.replace ":" "-" (meshPrefixText mesh) <> "-" <> serviceIdText own)

-- The values, as <service id>/<name>.json, which the workload sees as
-- /run/idr-mesh/shared.
valuesDirectory :: FilePath -> FilePath
valuesDirectory identity = identity </> "values"

-- Present while the values are as the agent read them from etcd since the
-- workload's namespace came up: netd writes it after such values, and removes
-- it when the namespace goes down or comes up, and before values that the
-- agent took from its retained snapshot. A restart of the workload keeps the
-- namespace, and so the values that the agent keeps current. Its name, which
-- no service ID has, keeps it apart from the values.
freshFile :: FilePath -> FilePath
freshFile identity = valuesDirectory identity </> ".fresh.json"

-- The trust bundle, which the workload sees as /etc/ssl/certs.
certsDirectory :: FilePath -> FilePath
certsDirectory identity = identity </> "certs"

-- Each trusted value's certificates alone, as <service id>/<name>.pem, which
-- the workload sees as /run/idr-mesh/trust.
trustDirectory :: FilePath -> FilePath
trustDirectory identity = identity </> "trust"

-- Where root proposes the service's values.
proposalsDirectory :: FilePath -> FilePath
proposalsDirectory identity = identity </> "proposals"

-- For root: by name of each value the service shares, as <name>.json, the
-- SHA-256 fingerprints of the certificates in it that every instance of the
-- service and of its peers that reports on it relies on.
reliedDirectory :: FilePath -> FilePath
reliedDirectory identity = identity </> "relied"

-- The instances of each declared peer service, as <service id>.json, which
-- the workload sees as /run/idr-mesh/peers.
peersDirectory :: FilePath -> FilePath
peersDirectory identity = identity </> "peers"

-- The host's public addresses, as addresses.json, which the workload sees as
-- /run/idr-mesh/host.
hostDirectory :: FilePath -> FilePath
hostDirectory identity = identity </> "host"

-- Whether the workload holds each of its service's leases, as <name>.json,
-- which the workload sees as /run/idr-mesh/leases.
leasesDirectory :: FilePath -> FilePath
leasesDirectory identity = identity </> "leases"
