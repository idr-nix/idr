{-# LANGUAGE OverloadedStrings #-}

-- The worker's generated configuration and the names derived from it.
module Settings where

import Control.Monad (unless)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.ByteString qualified as B
import Data.Char (isAsciiLower, isDigit)
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word32)
import GHC.Generics (Generic)

data Settings = Settings
  { unit :: Text,
    -- The runtime directory, with the part that the worker sees below it.
    run :: FilePath,
    metricsFile :: FilePath,
    meshControl :: [String],
    identityFile :: FilePath,
    runtimeFile :: FilePath,
    -- The primary CNI writes its chain here once it is ready.
    cniConfig :: FilePath,
    -- Only for a worker whose kubelet does not renew its certificate.
    client :: Maybe ClientFiles,
    api :: Api,
    dns :: Dns,
    capacity :: Int,
    scheduleCapacity :: Bool,
    templates :: Map Text Template
  }
  deriving (Generic)

instance FromJSON Settings

data ClientFiles = ClientFiles {certificate :: FilePath, key :: FilePath}
  deriving (Generic)

instance FromJSON ClientFiles

-- What kubernetes-node publishes about the running worker, as host paths.
data Runtime = Runtime
  { -- New whenever the worker's namespaces are.
    generation :: Maybe Text,
    rootUID :: Word32,
    rootGID :: Word32,
    kubeletRoot :: FilePath,
    kubeletUnit :: Text,
    criSocket :: FilePath,
    -- Kubelet's current certificate and key in one file, when it renews them.
    clientCertificate :: Maybe FilePath,
    -- The first process of the worker's PID namespace, when it has its own.
    firstProcess :: Maybe (Int, Integer)
  }

instance FromJSON Runtime where
  parseJSON = withObject "worker runtime" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "Unknown version of the worker runtime")
    root <- o .: "ids" >>= (.: "root")
    kubelet <- o .: "kubelet"
    cri <- o .: "cri"
    first <- o .:? "init"
    Runtime
      <$> o .:? "generation"
      <*> root .: "uid"
      <*> root .: "gid"
      <*> kubelet .: "hostRoot"
      <*> kubelet .: "unit"
      <*> cri .: "socket"
      <*> kubelet .:? "clientCertificate"
      <*> mapM (\i -> (,) <$> i .: "pid" <*> i .: "startTime") (first :: Maybe Object)

data Api = Api {server :: Text, caFile :: FilePath, tlsServerName :: Maybe Text}
  deriving (Generic)

instance FromJSON Api

data Dns = Dns {address :: Text, upstreams :: [Text]}
  deriving (Generic)

instance FromJSON Dns

data Template = Template
  { generation :: Text,
    -- The name of the machine's idr.mesh.templates entry.
    profile :: Text,
    serviceID :: Text,
    shared :: Bool,
    required :: Bool,
    dns :: Bool,
    credentials :: Map Text Credential,
    -- Present when the template trusts a peer's certificates.
    trust :: Maybe Trust
  }
  deriving (Generic)

instance FromJSON Template

-- How a container adopts a new CA bundle. `Reread` declares that the
-- application opens the file for every connection.
data Trust = Trust {onChange :: OnChange, reload :: ReloadPolicy}
  deriving (Generic)

instance FromJSON Trust

data OnChange = None | Reload | Replace | Reread deriving (Eq, Show, Generic)

instance FromJSON OnChange

data Delivery = Projection | Secret deriving (Eq, Show, Generic)

instance FromJSON Delivery

data OnFailure = Serve | Unready deriving (Eq, Show, Generic)

instance FromJSON OnFailure

data Credential = Credential
  { generation :: Text,
    delivery :: Delivery,
    file :: Maybe Text,
    secret :: Maybe SecretKey,
    onChange :: OnChange,
    reload :: ReloadPolicy
  }
  deriving (Generic)

instance FromJSON Credential

data SecretKey = SecretKey {name :: Text, key :: Text}
  deriving (Eq, Ord, Show, Generic)

instance FromJSON SecretKey

data ReloadPolicy = ReloadPolicy
  { signal :: Word32,
    check :: [Text],
    timeoutSeconds :: Int,
    onFailure :: OnFailure,
    coordinated :: Bool
  }
  deriving (Generic)

instance FromJSON ReloadPolicy

digest :: B.ByteString -> Text
digest bytes = T.pack (show (hash bytes :: Digest SHA256))

-- Every component is followed by a NUL, which none of them can contain.
framed :: [Text] -> B.ByteString
framed = B.concat . concatMap (\part -> [T.encodeUtf8 part, B.singleton 0])

-- The mesh's key of a sandbox's attachment. A DEL can recompute it from what
-- every CNI call carries.
attachmentKey :: Text -> Text -> Text
attachmentKey unitName sandbox = digest (framed ["idr-pod-mesh-v1", unitName, sandbox])

isLabel :: Text -> Bool
isLabel name =
  not (T.null name)
    && T.length name <= 63
    && T.all (\c -> isAsciiLower c || isDigit c || c == '-') name
    && T.head name /= '-'
    && T.last name /= '-'

-- Stable through rescheduling. The bindings' documentation describes it, and
-- names with the suffix are always derived ones.
instanceName :: Bool -> Text -> Text -> Text
instanceName qualified namespace pod
  | not qualified && isLabel pod && not (derived pod) = pod
  | otherwise = readable <> "-m" <> T.take 20 (digest (B.intercalate "\0" (map T.encodeUtf8 ["idr-pod-mesh/v1", namespace, pod])))
  where
    readable = T.dropWhileEnd (== '-') (T.take 41 (T.map (\c -> if c == '.' then '-' else c) (if qualified then namespace <> "-" <> pod else pod)))
    derived name =
      let (rest, suffix) = T.splitAt (T.length name - 22) name
       in T.length name > 22 && not (T.null rest) && "-m" `T.isPrefixOf` suffix && T.all (\c -> isDigit c || (c >= 'a' && c <= 'f')) (T.drop 2 suffix)
