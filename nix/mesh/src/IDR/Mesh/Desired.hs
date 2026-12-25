{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- What the agent wants installed for one workload. The agent derives it from
-- discovery, health and the host's addresses. netd validates it, derives each
-- peer's address itself and chooses every secret from its own key store.
module IDR.Mesh.Desired (Desired (..), Peer (..), Endpoint (..)) where

import Control.Monad (when)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Map.Strict (Map)
import Data.Text (Text)
import GHC.Generics (Generic)
import IDR.Mesh.Etcd.Types (Revision)
import IDR.Mesh.Identity (InstanceId, InstanceName, ServiceId)
import IDR.Mesh.PSK.Secret (PskHash)
import IDR.Mesh.PeerData (Advert)
import IDR.Mesh.PublicKey (PublicKey)
import IDR.Mesh.Readiness (Readiness)
import IDR.Mesh.Transport (Machine)

data Desired = Desired
  { -- The discovery snapshot this state derives from.
    revision :: Revision,
    -- This workload's adverts as its registration last appeared in etcd.
    published :: Map ServiceId Advert,
    -- The local name resolves even when no other member is ready.
    localName :: Maybe (InstanceId, InstanceName),
    peers :: [Peer]
  }
  deriving (Eq, Generic)

instance ToJSON Desired

instance FromJSON Desired

-- Every instance of a declared peer service that discovery keeps.
data Peer = Peer
  { service :: ServiceId,
    instanceId :: InstanceId,
    instanceName :: Maybe InstanceName,
    publicKey :: PublicKey,
    -- The peer's registration grants this workload's service.
    accepts :: Bool,
    -- The PSK both adverts agree on.
    agreed :: Maybe PskHash,
    -- Both registrations are in etcd, so both ends see the same agreement.
    present :: Bool,
    -- Set when this end initiates: the peer's stable address, or its first
    -- healthy one.
    endpoint :: Maybe Endpoint,
    -- Set when the peer initiates: its stable or first address, where this
    -- end's own traffic opens the session while the peer's handshake has not
    -- come. At a stable address this end also keeps the path open itself.
    -- Missing in desired state written before.
    contact :: Maybe Endpoint,
    -- The peer instance's relative capacity; 1 when absent.
    weight :: Maybe Int,
    -- Missing in desired state written before workload health was supported.
    readiness :: Maybe Readiness
  }
  deriving (Eq, Generic)

instance ToJSON Peer

instance FromJSON Peer

-- Persist the machine key so reapplying a workload while etcd is down
-- never restores an endpoint under a retired transport prefix.
data Endpoint = Direct Text Int | ViaMachine Machine Int deriving (Eq)

instance ToJSON Endpoint where
  toJSON (Direct host port) = object ["host" .= host, "port" .= port]
  toJSON (ViaMachine machine port) = object ["machine" .= machine, "port" .= port]

instance FromJSON Endpoint where
  parseJSON = withObject "mesh peer endpoint" $ \o -> do
    port <- o .: "port"
    when (port < 1 || port > 65535) (fail "Invalid mesh peer endpoint port")
    -- A request in flight during a switch may carry a literal transport
    -- address. Installing it as a direct endpoint would pin the old prefix.
    literalAlias <- o .:? "stable" .!= False
    when literalAlias (fail "Expected a machine identity for a stable endpoint")
    machine <- o .:? "machine"
    case machine of
      Just key -> pure (ViaMachine key port)
      Nothing -> Direct <$> o .: "host" <*> pure port
