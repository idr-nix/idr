{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}

-- What the module declares for a service's units, at the same path in every
-- generation. A unit reads it when it starts, and a deployment restarts the
-- unit for a change of what it reads.
module IDR.RustFS.Declaration
  ( Declaration (..),
    Cluster (..),
    Control (..),
    readDeclaration,
  )
where

import Control.Monad (unless)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Text (Text)
import GHC.Generics (Generic)

data Cluster = Cluster
  { -- Members of each pool.
    members :: Int,
    -- The stored value of the pools, as the workload reads it.
    registry :: FilePath,
    rebalance :: Bool
  }
  deriving (Show, Generic, FromJSON)

-- What the unit that changes the cluster works with.
data Control = Control
  { -- The mesh directory for proposals, or the local access record's directory.
    directory :: FilePath,
    -- The lease of the one member that changes the cluster, and the command
    -- that tells whether the service follows this member's declaration.
    lease :: Maybe FilePath,
    check :: [String],
    metrics :: FilePath,
    accessKey :: Text,
    region :: Text,
    -- The declared buckets, policies and users, and the credential with
    -- the users' secret keys by access key.
    access :: FilePath,
    keys :: FilePath
  }
  deriving (Show, Generic, FromJSON)

data Declaration = Declaration
  { unit :: Text,
    server :: FilePath,
    meshId :: Text,
    port :: Int,
    -- Drives of each member, which the units see as 1, 2, … below one
    -- directory, the same in every member.
    drives :: Int,
    drivesDirectory :: FilePath,
    -- The unit's state directories, which the drives link to, as the unit
    -- and as the host see them.
    stateDirectories :: [FilePath],
    hostDrives :: [FilePath],
    runtime :: FilePath,
    -- Variables that name a file, by the credential that is the file, and
    -- variables that RustFS takes from its environment alone, by the
    -- credential that holds each one's value.
    secretFiles :: Map Text FilePath,
    secretEnvironment :: Map Text FilePath,
    cluster :: Maybe Cluster,
    control :: Control
  }
  deriving (Show, Generic, FromJSON)

newtype Version = Version Int

instance FromJSON Version where
  parseJSON = withObject "declaration" (fmap Version . (.: "version"))

readDeclaration :: FilePath -> IO Declaration
readDeclaration file = do
  bytes <- BS.readFile file
  either (fail . ((file <> ": ") <>)) pure $ do
    Version version <- eitherDecodeStrict' bytes
    unless (version == 1) (Left "a declaration of another version")
    eitherDecodeStrict' bytes
