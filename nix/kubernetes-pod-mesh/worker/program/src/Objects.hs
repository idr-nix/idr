{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- The parts of Kubernetes objects that decide about an attachment.
module Objects where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as B
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Protocol (Bytes (..))
import Settings
import Text.Read (readMaybe)

data Pod = Pod
  { uid :: Text,
    version :: Integer,
    namespace :: Text,
    name :: Text,
    account :: Text,
    node :: Text,
    marker :: Maybe Text,
    deleting :: Bool,
    volumes :: [PodVolume],
    conditions :: Map Text Condition,
    gates :: [Text],
    -- Containers by the volumes that they mount.
    mounts :: Map Text [Text],
    -- Containers that can send raw packets, past the rules of the Pod's own
    -- mesh interface.
    raw :: [Text],
    -- Running container IDs, without the runtime's scheme.
    running :: Map Text Text
  }
  deriving (Eq, Show)

-- A Secret's key as a file, or a volume of the mesh driver.
data PodVolume
  = FromSecret {secretName :: Text, plugin :: Text, volume :: Text, paths :: Maybe (Map Text Text)}
  | FromMesh {volume :: Text}
  deriving (Eq, Show)

data Condition = Condition {status :: Text, reason :: Text, message :: Text}
  deriving (Eq, Show)

meta :: Object -> Parser Object
meta o = o .: "metadata"

-- Orders the states of one object. The API server compares them as numbers.
revision :: Object -> Parser Integer
revision m = m .: "resourceVersion" >>= maybe (fail "Invalid resourceVersion") pure . readMaybe

listed :: (FromJSON a) => Object -> Key -> Parser [a]
listed o k = fromMaybe [] <$> o .:? k

instance FromJSON Pod where
  parseJSON = withObject "Pod" $ \o -> do
    m <- meta o
    spec <- o .: "spec"
    state <- o .:? "status" .!= mempty
    annotations <- m .:? "annotations" .!= Map.empty
    deleted <- m .:? "deletionTimestamp" :: Parser (Maybe Text)
    vols <- listed spec "volumes"
    found <- mapM condition =<< listed state "conditions"
    wanted <- mapM (.: "conditionType") =<< listed spec "readinessGates"
    containers <- (++) <$> listed state "containerStatuses" <*> listed state "initContainerStatuses"
    live <- mapM container containers
    declared <- concat <$> mapM (listed spec) ["containers", "initContainers", "ephemeralContainers"]
    mounted <- mapM mountsOf declared
    rawSockets <- mapM privilege declared
    Pod
      <$> m .: "uid"
      <*> revision m
      <*> m .: "namespace"
      <*> m .: "name"
      <*> spec .:? "serviceAccountName" .!= "default"
      <*> spec .:? "nodeName" .!= ""
      <*> pure (Map.lookup "idr.io/pod-mesh" (annotations :: Map Text Text))
      <*> pure (isJust deleted)
      <*> (concat <$> mapM podVolume vols)
      <*> pure (Map.fromList found)
      <*> pure wanted
      <*> pure (Map.fromListWith (++) (concat mounted))
      <*> pure (concat rawSockets)
      <*> pure (Map.fromList (mapMaybe id live))
    where
      condition c = do
        kind <- c .: "type"
        (kind,) <$> (Condition <$> c .: "status" <*> c .:? "reason" .!= "" <*> c .:? "message" .!= "")
      mountsOf c = do
        name <- c .: "name"
        found <- listed c "volumeMounts"
        mapM (\m -> (,[name]) <$> m .: "name") (found :: [Object])
      -- The runtime grants NET_RAW unless the container drops it. Containerd
      -- puts CAP_ before every name, so dropping CAP_NET_RAW has no effect.
      privilege c = do
        name <- c .: "name"
        security <- c .:? "securityContext" .!= mempty
        privileged <- security .:? "privileged" .!= False
        capabilities <- security .:? "capabilities" .!= mempty
        added <- listed capabilities "add"
        dropped <- listed capabilities "drop"
        let has = any (`elem` ["ALL", "NET_RAW"]) . map T.toUpper
            bare n = fromMaybe n (T.stripPrefix "CAP_" (T.toUpper n))
        pure [name | privileged || has (map bare added) || not (has dropped)]
      container c = do
        name <- c .: "name"
        ident <- c .:? "containerID" .!= ""
        state <- c .:? "state" .!= mempty
        active <- state .:? "running" :: Parser (Maybe Object)
        let bare = snd (T.breakOnEnd "://" ident)
        pure (if isJust active && not (T.null bare) then Just (name, bare) else Nothing)

podVolume :: Object -> Parser [PodVolume]
podVolume v = do
  name <- v .: "name"
  direct <- v .:? "secret"
  projected <- v .:? "projected"
  csi <- v .:? "csi"
  one <- mapM (\s -> fromSecret name "kubernetes.io~secret" s "secretName") (direct :: Maybe Object)
  sources <- maybe (pure []) (`listed` "sources") (projected :: Maybe Object)
  many <- concat <$> mapM (\s -> s .:? "secret" >>= maybe (pure []) (\x -> pure <$> fromSecret name "kubernetes.io~projected" x "name")) (sources :: [Object])
  driver <- maybe (pure Nothing) (.:? "driver") (csi :: Maybe Object)
  pure (maybe id (:) one many ++ [FromMesh name | driver == Just ("mesh.idr.io" :: Text)])
  where
    fromSecret name plugin s key = do
      items <- s .:? "items"
      chosen <- mapM (mapM (\i -> (,) <$> i .: "key" <*> i .: "path")) (items :: Maybe [Object])
      secret <- s .: key
      pure (FromSecret secret plugin name (Map.fromList <$> chosen))

-- Where the Pod finds a Secret's key, in every volume that has it.
secretPaths :: SecretKey -> Pod -> [(PodVolume, Text)]
secretPaths wanted pod =
  [ (v, path)
  | v@FromSecret {} <- pod.volumes,
    v.secretName == wanted.name,
    Just path <- [maybe (Just wanted.key) (Map.lookup wanted.key) v.paths]
  ]

data Binding = Binding
  { name :: Text,
    uid :: Text,
    version :: Integer,
    generation :: Integer,
    deleting :: Bool,
    namespace :: Text,
    namespaceUID :: Text,
    account :: Text,
    template :: Text,
    credentials :: Map Text [Text],
    trustContainers :: [Text],
    rawNetworkContainers :: [Text],
    approval :: Maybe Approval,
    rotations :: Map Text Rotation
  }
  deriving (Eq, Show)

data Approval = Approval
  { generation :: Integer,
    templateGeneration :: Text,
    template :: Text,
    trustContainers :: [Text],
    rawNetworkContainers :: [Text],
    grants :: Map Text [Text]
  }
  deriving (Eq, Show)

data Rotation = Rotation {generation :: Text, phase :: Text, attempt :: Text, turn :: Maybe Text}
  deriving (Eq, Show)

instance FromJSON Binding where
  parseJSON = withObject "PodMeshBinding" $ \o -> do
    m <- meta o
    spec <- o .: "spec"
    state <- o .:? "status" .!= mempty
    deleted <- m .:? "deletionTimestamp" :: Parser (Maybe Text)
    granted <- spec .:? "credentials" .!= Map.empty
    Binding
      <$> m .: "name"
      <*> m .: "uid"
      <*> revision m
      <*> m .: "generation"
      <*> pure (isJust deleted)
      <*> spec .: "namespace"
      <*> spec .: "namespaceUID"
      <*> spec .: "serviceAccountName"
      <*> spec .: "template"
      <*> mapM (`listed` "containers") (granted :: Map Text Object)
      <*> listed spec "trustContainers"
      <*> listed spec "rawNetworkContainers"
      <*> state .:? "approval"
      <*> state .:? "rotations" .!= Map.empty

instance FromJSON Approval where
  parseJSON = withObject "approval" $ \o -> do
    granted <- o .:? "grants" .!= Map.empty
    Approval
      <$> o .: "generation"
      <*> o .: "templateGeneration"
      <*> o .: "template"
      <*> listed o "trustContainers"
      <*> listed o "rawNetworkContainers"
      <*> mapM (`listed` "containers") (granted :: Map Text Object)

instance FromJSON Rotation where
  parseJSON = withObject "rotation" $ \o -> do
    turn <- o .:? "turn"
    Rotation <$> o .:? "generation" .!= "" <*> o .:? "phase" .!= "Independent" <*> o .:? "attempt" .!= "" <*> maybe (pure Nothing) (.:? "podUID") (turn :: Maybe Object)

data SecretVersion = SecretVersion {version :: Text, values :: Map Text B.ByteString}
  deriving (Eq)

instance FromJSON SecretVersion where
  parseJSON = withObject "Secret" $ \o -> do
    m <- meta o
    annotations <- m .:? "annotations" .!= Map.empty
    uid <- m .: "uid"
    revision <- m .: "resourceVersion"
    content <- o .:? "data" .!= Map.empty
    pure (SecretVersion (fromMaybe (uid <> "." <> revision) (Map.lookup ("idr.io/credential-generation" :: Text) annotations)) (Map.map (\(Bytes b) -> b) content))

data Grant = Grant {binding :: Binding, policy :: Template}

data Evidence = Evidence
  { bound, sameAccount, marked, live, approved, sameTemplate, rawAllowed :: Bool,
    current, offered, implemented :: Bool
  }

data Denial = Refused Text | Revoked Text
  deriving (Eq, Show)

denied :: Denial -> String
denied = \case
  Refused why -> T.unpack why
  Revoked why -> T.unpack why
