{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE UndecidableInstances #-}
{-# LANGUAGE NoFieldSelectors #-}

-- What the controller reads of Kubernetes objects and writes as its status.
module Objects where

import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import GHC.Generics (Generic, Rep)
import IDR.Kubernetes.Client (at, field, text)

-- Absent optional fields are left out, as in Kubernetes.
newtype Compact a = Compact a

instance (Generic a, GToJSON' Value Zero (Rep a)) => ToJSON (Compact a) where
  toJSON (Compact a) = genericToJSON defaultOptions {omitNothingFields = True} a

-- A Node's capability to serve a template, with its generation as the value.
nodeLabel :: Text -> Text
nodeLabel = ("idr.io.node-restriction.kubernetes.io/pod-mesh-" <>)

mark, stateKey, finalizer, declarationKey, retryKey, probeKey, trust :: Text
mark = "idr.io/pod-mesh"
stateKey = "idr.io/pod-mesh-state"
finalizer = mark
declarationKey = "idr.io/pod-mesh-declaration"
retryKey = "idr.io/pod-mesh-retry"
probeKey = "idr.io/pod-mesh-probe"
trust = "trust"

data Credential = Credential {delivery, generation, onChange :: Text, coordinated :: Bool, timeoutSeconds :: Integer}
  deriving (Eq, Show, Generic, FromJSON)

data Imperative = Imperative {namespaces, credentials :: [Text]}
  deriving (Eq, Show, Generic, FromJSON)

data TemplateSpec = TemplateSpec
  { admission, generation, serviceID, dns, resolver, onBindingChange, onAddressChange :: Text,
    shared, required, readinessGate, trust :: Bool,
    drainSeconds :: Integer,
    credentials :: Map Text Credential,
    imperative :: Maybe Imperative
  }
  deriving (Eq, Show, Generic, FromJSON)

data Template = Template {name, declaration :: Text, spec :: TemplateSpec} deriving (Eq, Show)

template :: Value -> Either String Template
template v = Template (meta v "name") (annotation v declarationKey) <$> parse (field v "spec")

data Grant = Grant {containers :: [Text], mountPath :: Maybe Text}
  deriving (Eq, Show, Generic, FromJSON)
  deriving (ToJSON) via Compact Grant

data BindingSpec = BindingSpec
  { namespace, namespaceUID, serviceAccountName, template, wait :: Text,
    containers, trustContainers, rawNetworkContainers :: [Text],
    credentials :: Map Text Grant
  }
  deriving (Eq, Show, Generic, FromJSON)

data Approval = Approval
  { generation :: Integer,
    revision, template, templateGeneration, dns :: Text,
    readinessGate :: Bool,
    drainSeconds :: Integer,
    credentials :: Map Text Text,
    -- | What the binding granted, for workers while a later change is undecided.
    containers, trustContainers, rawNetworkContainers :: [Text],
    grants :: Map Text Grant
  }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Change = Change {id :: Text, synchronous :: Bool, since :: UTCTime}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Holder = Holder {podUID, podName :: Text, deadline :: UTCTime}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Failure = Failure {podUID, podName, message :: Text, revisions :: [Text], retry :: Text}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Rotation = Rotation
  { generation, phase, attempt :: Text,
    superseded :: Maybe [Text],
    turn :: Maybe Holder,
    failure :: Maybe Failure
  }
  deriving (Eq, Show, Generic, FromJSON)
  deriving (ToJSON) via Compact Rotation

data Counts = Counts {attached, ready, stale, blocked :: Int}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Condition = Condition {kind, status, reason, message :: Text, observedGeneration :: Integer, lastTransitionTime :: UTCTime}
  deriving (Eq, Show)

instance ToJSON Condition where
  toJSON c = object ["type" .= c.kind, "status" .= c.status, "reason" .= c.reason, "message" .= c.message, "observedGeneration" .= c.observedGeneration, "lastTransitionTime" .= c.lastTransitionTime]

instance FromJSON Condition where
  parseJSON = withObject "condition" $ \o ->
    Condition <$> o .: "type" <*> o .: "status" <*> o .: "reason" <*> o .:? "message" .!= "" <*> o .:? "observedGeneration" .!= 0 <*> o .: "lastTransitionTime"

data Status = Status
  { observedGeneration :: Maybe Integer,
    -- | The declaration that the binding and its template had in common.
    declaration :: Maybe Text,
    approval :: Maybe Approval,
    change :: Maybe Change,
    rotations :: Maybe (Map Text Rotation),
    pods :: Maybe Counts,
    conditions :: Maybe [Condition]
  }
  deriving (Eq, Show, Generic, FromJSON)
  deriving (ToJSON) via Compact Status

blank :: Status
blank = Status Nothing Nothing Nothing Nothing Nothing Nothing Nothing

data Binding = Binding
  { name, uid, declaration, retry, created :: Text,
    generation :: Integer,
    deleting, finalized :: Bool,
    spec :: BindingSpec,
    status :: Status
  }
  deriving (Show)

binding :: Value -> Either String Binding
binding v = do
  spec <- parse (field v "spec")
  pure
    Binding
      { name = meta v "name",
        uid = meta v "uid",
        declaration = annotation v declarationKey,
        retry = annotation v retryKey,
        created = meta v "creationTimestamp",
        generation = generationOf v,
        deleting = deleted v,
        finalized = String finalizer `elem` array (at v ["metadata", "finalizers"]),
        spec,
        -- An unreadable status authorizes nothing.
        status = either (const blank) Prelude.id (parse (field v "status"))
      }

data Copy = Copy {started, available, projected, attempt, result :: Text}
  deriving (Eq, Show)

instance FromJSON Copy where
  parseJSON = withObject "credential" $ \o ->
    let text' k = o .:? k .!= "" in Copy <$> text' "started" <*> text' "available" <*> text' "projected" <*> text' "attempt" <*> text' "result"

data Report = Report {binding :: Text, addressChanged :: Bool, credentials :: Map Text Copy}
  deriving (Eq, Show)

instance FromJSON Report where
  parseJSON = withObject "report" $ \o -> do
    version <- o .: "version"
    if version /= (1 :: Int) then fail "a report of another version" else Report <$> o .: "binding" <*> o .:? "addressChanged" .!= False <*> o .:? "credentials" .!= Map.empty

data Pod = Pod
  { name, uid :: Text,
    -- | The controller and its revision, which a new application version changes.
    owner, revision :: Text,
    ready, terminating, finished, scheduled :: Bool,
    -- | Whether a Job runs it. Replacing it could repeat work.
    job :: Bool,
    selector :: Map Text Text,
    grace :: Integer,
    -- | UID of the binding and revision that admission gave the Pod.
    marked :: Maybe (Text, Text),
    -- | Containers that can send raw packets.
    raw :: [Text],
    -- | Whether its worker took it off the mesh, for good.
    revoked :: Bool,
    report :: Maybe Report
  }
  deriving (Eq, Show)

pod :: Value -> Pod
pod v =
  Pod
    { name = meta v "name",
      uid = meta v "uid",
      owner,
      revision = owner <> "/" <> text v ["metadata", "labels", "controller-revision-hash"],
      ready = condition "Ready" == String "True",
      terminating = deleted v,
      finished = text v ["status", "phase"] `elem` ["Succeeded", "Failed"],
      scheduled = text v ["spec", "nodeName"] /= "",
      job = maybe False (\o -> text o ["kind"] == "Job") controller,
      selector = either (const Map.empty) Prelude.id (parse (at v ["spec", "nodeSelector"])),
      grace = case at v ["spec", "terminationGracePeriodSeconds"] of
        Number n -> round n
        _ -> 30,
      marked = case T.splitOn "/" (annotation v mark) of
        [_, b, r] -> Just (b, r)
        _ -> Nothing,
      raw = [text c ["name"] | kind <- ["containers", "initContainers", "ephemeralContainers"], c <- array (at v ["spec", kind]), capability "add" ["NET_RAW", "CAP_NET_RAW"] c || not (capability "drop" ["ALL", "NET_RAW"] c)],
      revoked = annotation v mark /= "" && condition mark == String "False" && condition' "reason" mark == String "Revoked",
      report = case condition' "message" stateKey of
        String s -> either (const Nothing) Just (eitherDecodeStrict (TE.encodeUtf8 s))
        _ -> Nothing
    }
  where
    controller = listToMaybe [o | o <- array (at v ["metadata", "ownerReferences"]), field o "controller" == Bool True]
    owner = maybe (meta v "uid") (`text` ["uid"]) controller
    condition = condition' "status"
    -- containerd puts CAP_ before every name, so only the plain one is dropped.
    capability key names c = any (`elem` names) [T.toUpper x | String x <- array (at c ["securityContext", "capabilities", key])]
    condition' key kind = case [c | c <- array (at v ["status", "conditions"]), text c ["type"] == kind] of
      c : _ -> field c key
      [] -> Null

-- A PodReplacement, the maintenance controller's interface for safe eviction.
data Request = Request {name, uid, podUID, generation, mode, stage, reason, message, owner :: Text, created :: Maybe UTCTime}
  deriving (Eq, Show)

request :: Value -> Request
request v =
  Request
    { name = meta v "name",
      uid = meta v "uid",
      podUID = text v ["spec", "pod", "uid"],
      generation = text v ["spec", "generation"],
      mode = text v ["spec", "mode"],
      stage = text v ["status", "phase"],
      reason = text v ["status", "reason"],
      message = text v ["status", "message"],
      owner = case array (at v ["metadata", "ownerReferences"]) of
        [o] | text v ["spec", "requester"] == "pod-mesh", text o ["kind"] == "PodMeshBinding" -> text o ["uid"]
        _ -> "",
      created = either (const Nothing) Just (parse (at v ["metadata", "creationTimestamp"]))
    }

parse :: (FromJSON a) => Value -> Either String a
parse v = case fromJSON v of
  Success a -> Right a
  Error e -> Left e

array :: Value -> [Value]
array (Array xs) = toList xs
array _ = []

meta :: Value -> Key -> Text
meta v k = text v ["metadata", k]

annotation :: Value -> Text -> Text
annotation v k = text v ["metadata", "annotations", Key.fromText k]

deleted :: Value -> Bool
deleted v = at v ["metadata", "deletionTimestamp"] /= Null

generationOf :: Value -> Integer
generationOf v = case at v ["metadata", "generation"] of
  Number n -> round n
  _ -> 0

digest :: (ToJSON a) => a -> Text
digest = T.take 32 . T.pack . show . hashWith SHA256 . BL.toStrict . encode

rotationsOf :: Status -> Map Text Rotation
rotationsOf s = fromMaybe Map.empty s.rotations
