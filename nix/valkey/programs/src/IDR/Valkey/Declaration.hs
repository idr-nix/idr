{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}

-- What the module declares for a service's units, at the same path in
-- every generation: a deployment changes it under the running units, which
-- read it at each step.
module IDR.Valkey.Declaration
  ( Declaration (..),
    Paths (..),
    Persistence (..),
    Directive (..),
    Argument (..),
    Client (..),
    Sentinel (..),
    Cluster (..),
    Automatic (..),
    Exporter (..),
    readDeclaration,
  )
where

import Control.Monad (unless)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Text (Text)
import GHC.Generics (Generic)

-- A directive's argument: text, a secret's path, or a secret's content,
-- which the program reads.
data Argument = Text Text | Path FilePath | Content FilePath
  deriving (Show)

instance FromJSON Argument where
  parseJSON = withObject "argument" $ \o -> do
    text <- o .:? "text"
    path <- o .:? "path"
    content <- o .:? "content"
    case (text, path, content) of
      (Just t, Nothing, Nothing) -> pure (Text t)
      (Nothing, Just p, Nothing) -> pure (Path p)
      (Nothing, Nothing, Just c) -> pure (Content c)
      _ -> fail "an argument is one of text, path or content"

data Directive = Directive {name :: Text, arguments :: [Argument]}
  deriving (Show, Generic, FromJSON)

-- Passwords by their keys in the declaration's file of passwords.
data Client = Client {rules :: [Text], passwords :: [Text]}
  deriving (Show, Generic, FromJSON)

data Paths = Paths {state :: FilePath, runtime :: FilePath, sentinelRuntime :: FilePath}
  deriving (Show, Generic, FromJSON)

data Persistence = Persistence {appendonly :: Bool, dbfilename :: FilePath, appenddirname :: FilePath, appendfilename :: FilePath}
  deriving (Show, Generic, FromJSON)

data Sentinel = Sentinel
  { port :: Int,
    initialPrimary :: Bool,
    voters :: Int,
    -- A member that runs the Sentinel alone, without data.
    arbiter :: Bool,
    quorum :: Int,
    -- As `sentinel <directive> valkey`, and Sentinel's own directives.
    monitor :: [Directive],
    directives :: [Directive]
  }
  deriving (Show, Generic, FromJSON)

data Automatic = Automatic {width :: Int, busPort :: Int, file :: FilePath, rebalance :: Maybe Bool}
  deriving (Show, Generic, FromJSON)

data Cluster = Cluster
  { shard :: Text,
    shards :: Map Text Int,
    -- Whether this member is its shard's preferred primary.
    primary :: Bool,
    busPort :: Int,
    -- The first and last slot that the shard takes as the cluster forms.
    share :: Maybe (Integer, Integer),
    initialEpoch :: Maybe Int
  }
  deriving (Show, Generic, FromJSON)

-- The exporters' user `idr-metrics`, by its rules at the server and at the
-- Sentinel.
data Exporter = Exporter {rules :: [Text], sentinelRules :: [Text]}
  deriving (Show, Generic, FromJSON)

data Declaration = Declaration
  { unit :: Text,
    server :: FilePath,
    paths :: Paths,
    port :: Int,
    -- A JSON object of every password by its key.
    passwords :: Maybe FilePath,
    persistence :: Persistence,
    directives :: [Directive],
    -- Names of the directives that a reload sets in the running server.
    live :: [Text],
    clients :: Map Text Client,
    -- The passwords of the members' user idr, with Sentinel or a cluster:
    -- the first is used, all are accepted.
    members :: [Text],
    -- The mesh's peer file of the service's own ID.
    peers :: FilePath,
    sentinel :: Maybe Sentinel,
    cluster :: Maybe Cluster,
    automatic :: Maybe Automatic,
    exporter :: Maybe Exporter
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
