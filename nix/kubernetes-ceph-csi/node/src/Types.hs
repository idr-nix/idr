module Types where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Kernel (MountId)
import Keys (Ceph)
import MAlonzo.Code.ForeignPolicy qualified as Policy

-- Public settings from the module.
data Settings = Settings
  { driver :: Text,
    -- The driver's own socket and the tree it mounts in, for the host only.
    backend, volumes, state, metrics :: FilePath,
    fsGroupPolicy :: Text,
    -- The worker's runtime description.
    worker :: FilePath,
    -- The API server's URL without a path, the path below which it serves
    -- the API, and how to verify it.
    server, prefix :: Text,
    tlsServerName :: Maybe Text,
    caFile :: FilePath,
    -- Host files with a certificate and key that were issued in advance.
    credentials :: [FilePath],
    -- The driver and a file with its arguments from the chart.
    program, arguments :: FilePath,
    -- How to ask Ceph whether it accepts a stage Secret's clients.
    ceph :: Ceph
  }
  deriving (Generic, FromJSON)

data Segment = Segment {inside, host, count :: Integer} deriving (Eq, Show, Generic, FromJSON)

data Init = Init {pid, startTime :: Integer} deriving (Eq, Show, Generic, FromJSON)

-- The parts of /run/idr-kubernetes-runtime/<unit>.json used here.
data Worker = Worker
  { node :: Text,
    -- New whenever the worker's namespaces are created.
    generation :: Text,
    userNamespace :: FilePath,
    -- The init of the worker's PID namespace and its start time.
    init :: Init,
    segments :: [Segment],
    firstSlot, slotSize, exposed :: Integer,
    kubelet :: Text,
    -- Kubelet's rotating client certificate and key in one file, if it has one.
    credential :: Maybe FilePath
  }

instance FromJSON Worker where
  parseJSON = withObject "worker" $ \o -> do
    version <- o .: "version"
    isolation <- o .: "isolation"
    if version /= (1 :: Int) || isolation /= ("userNamespace" :: Text)
      then fail "Expected a running version 1 worker with its own user namespace"
      else do
        namespaces <- o .: "namespaces"
        ids <- o .: "ids"
        slots <- ids .: "slots"
        kubelet <- o .: "kubelet"
        Worker
          <$> o .: "node"
          <*> o .: "generation"
          <*> namespaces .: "user"
          <*> o .: "init"
          <*> ids .: "map"
          <*> slots .: "first"
          <*> slots .: "size"
          <*> slots .: "exposed"
          <*> kubelet .: "root"
          <*> kubelet .:? "clientCertificate"

-- The first ID of a Pod's slot as the worker counts it, or the worker's
-- own IDs for a Pod that shares its user namespace.
data Slot = Shared | Slot Integer deriving (Eq, Ord, Show, Generic, FromJSON, ToJSON)

-- A target in the worker's view. The slot is reserved and each mount recorded
-- before it is attached. All of it ends with the worker's namespaces.
data View = View {generation :: Text, slot :: Maybe Slot, placeholder :: Maybe MountId, mounts :: [MountId]}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- The Pod as namespace/name, for messages.
data Grant = Grant {handle :: Text, readonly, isolated, grouped :: Bool, view :: Maybe View, podName :: Text}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Target = Target {pod, volume :: Text} deriving (Eq, Ord, Show)

-- Neither part can contain a slash.
label :: Target -> Text
label target = target.pod <> "/" <> target.volume

data Entry = Entry {pod, volume :: Text, grant :: Grant} deriving (Generic, FromJSON, ToJSON)

-- What kubelet staged a volume with: a digest of the credentials, and the
-- Secret that held them, as namespace/name. The volume is the
-- PersistentVolume's name, the cluster its Ceph cluster's ID.
data Credential = Credential {digest, secret, volume :: Text, cluster :: Maybe Text} deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- Staged volumes by handle with their attachments and credentials, Pods'
-- volumes, the digest of each stage Secret's data as last read, and by such
-- a digest the clusters that accepted the credentials when last asked.
data Records = Records {stages :: Map Text Text, grants :: Map Target Grant, credentials :: Map Text Credential, secrets :: Map Text Text, accepted :: Map Text [Text]} deriving (Eq, Show)

instance ToJSON Records where
  toJSON r = object ["stages" .= r.stages, "grants" .= [Entry t.pod t.volume g | (t, g) <- M.toList r.grants], "credentials" .= r.credentials, "secrets" .= r.secrets, "accepted" .= r.accepted]

instance FromJSON Records where
  parseJSON = withObject "records" $ \o -> do
    entries <- o .: "grants" :: Parser [Entry]
    Records <$> o .: "stages" <*> pure (M.fromList [(Target e.pod e.volume, e.grant) | e <- entries]) <*> o .: "credentials" <*> o .: "secrets" <*> o .: "accepted"

-- The single range in kubelet's userns file.
data Assigned = Assigned {first, size :: Integer}

instance FromJSON Assigned where
  parseJSON = withObject "userns" $ \o -> do
    users <- mapM mapping =<< o .: "uidMappings"
    groups <- mapM mapping =<< o .: "gidMappings"
    case users of
      [(0 :: Integer, first, size)] | users == groups -> pure Assigned {first, size}
      _ -> fail "Expected one identical range for UIDs and GIDs"
    where
      mapping :: Value -> Parser (Integer, Integer, Integer)
      mapping = withObject "mapping" $ \m -> (,,) <$> m .: "containerId" <*> (m .: "hostId" :: Parser Integer) <*> (m .: "length" :: Parser Integer)

component :: Text -> Bool
component t = not (T.null t) && T.length t <= 253 && t `notElem` [".", ".."] && T.all (\c -> c /= '/' && c > ' ' && c /= '\DEL') t

-- The envelope of IDR.Common.State. A file of another version is an error.
newtype Versioned = Versioned Records

instance FromJSON Versioned where
  parseJSON = withObject "state" $ \o -> do
    version <- o .: "version"
    if version == (1 :: Int) then Versioned <$> o .: "state" else fail "Volume records of another version"

-- The host's first ID for a range of the worker's IDs.
hostId :: Worker -> Integer -> Integer -> Maybe Integer
hostId worker first size = case mapMaybe fit worker.segments of
  [found] -> Just found
  _ -> Nothing
  where
    fit s = Policy.locate s.inside s.host s.count first size

rootId :: Worker -> Maybe Word
rootId worker = fromIntegral <$> hostId worker 0 1
