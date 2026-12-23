{-# LANGUAGE OverloadedStrings #-}

-- The declared state of a cluster (cluster.json), and its entities with
-- their keys, which are a secret of their own.
module IDR.Ceph.Apply.Declared
  ( Declared (..),
    Pool (..),
    CrushRule (..),
    Limits (..),
    Subvolume (..),
    OsdSlot (..),
    Filesystem (..),
    RbdPool (..),
    Image (..),
    Snapshot (..),
    Parent (..),
    PoolMirroring (..),
    MirrorPeer (..),
    FsPeer (..),
    RgwUser (..),
    RgwAccount (..),
    RgwRole (..),
    RgwBucket (..),
    Roster (..),
    Dashboard (..),
    DashboardUser (..),
    Site (..),
    Secrets (..),
    SecretKey,
    secretKeyText,
    PoolType (..),
    Granted (..),
    Key,
    keyText,
    readDeclared,
    readSecrets,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), Value, withObject, withText, (.!=), (.:), (.:?))
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List.NonEmpty (NonEmpty)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Read (decimal)
import IDR.Ceph.Mesh (assigned, awaiting, workloadName)
import IDR.Ceph.Types
import IDR.Common.State (decodeJson, readJson)
import System.FilePath ((</>))

data ControlStore = ControlStore FilePath FilePath

instance FromJSON ControlStore where
  parseJSON = withObject "control store" $ \o -> ControlStore <$> o .: "value" <*> o .: "stores"

data Declared = Declared
  { conf :: FilePath,
    keyring :: FilePath,
    control :: Maybe ControlStore,
    fsid :: Text,
    -- The administrator's keyring.
    adminKeyring :: FilePath,
    -- The secret with the entities.
    auth :: FilePath,
    -- The mesh's file of the lease of the machine that applies.
    lease :: FilePath,
    status :: FilePath,
    -- The mesh's command that tells whether the cluster follows this
    -- machine's declaration.
    check :: NonEmpty String,
    mons :: [Name],
    -- Replicated CRUSH rules and erasure code profiles, by their names.
    crushRules :: Map Name CrushRule,
    profiles :: Map Name (Map Name Text),
    -- Each OSD's UUID, and whether it is out.
    osds :: Map Name OsdSlot,
    -- The central configuration: sections, their options and values.
    config :: Map Name (Map Name Text),
    modules :: [Name],
    pools :: Map Name Pool,
    -- The properties that pools which Ceph made itself are to have.
    existingPoolProperties :: Map PoolName (Map Name Text),
    filesystems :: Map Name Filesystem,
    -- The RBD namespaces and images of pools.
    rbd :: Map Name RbdPool,
    -- The RADOS gateway's users, by their IDs.
    rgwUsers :: Map Name RgwUser,
    -- The gateway's accounts, by their IDs, and its roles.
    rgwAccounts :: Map Text RgwAccount,
    rgwRoles :: [RgwRole],
    -- The gateway's buckets, and where a gateway answers S3, through which
    -- they are made.
    rgwBuckets :: Map Name RgwBucket,
    rgwEndpoint :: Maybe Text,
    -- The gateways' realm, zone group and zone, when the declaration has them.
    rgwSite :: Maybe Site,
    -- The lists that the cluster's services keep, with their declared entries.
    rosters :: Map Roster [Text],
    -- The dashboard's users and certificate, when the managers have it.
    dashboard :: Maybe Dashboard,
    -- The entities and the users' access keys that the secrets must have.
    entityNames :: [Name],
    accessKeys :: Map Name [Name]
  }

data PoolType = Replicated | Erasure
  deriving (Eq)

data Pool = Pool
  { poolType :: PoolType,
    profile :: Maybe Name,
    application :: Map Name (Map Name Text),
    poolQuota :: Limits,
    properties :: Map Name Text
  }

data Filesystem = Filesystem
  { metadataPool :: Name,
    dataPools :: [Name],
    fsProperties :: Map Name Text,
    subvolumeGroups :: [Name],
    subvolumes :: [Subvolume],
    -- Where the filesystem's mirrored directories go, when it is mirrored.
    fsMirroring :: Maybe (Map Name FsPeer)
  }

-- A pool's namespaces and images, and its mirroring, when declared.
data RbdPool = RbdPool {namespaces :: [Name], images :: [Image], poolMirroring :: Maybe PoolMirroring}

-- A pool's RBD mirroring: its mode, and the clusters that it replicates
-- with, by their site names.
data PoolMirroring = PoolMirroring {mirrorMode :: Text, mirrorPeers :: Map Name MirrorPeer}

-- A peer: as which client of it the mirror reaches the cluster, and which
-- way images go.
data MirrorPeer = MirrorPeer {peerClient :: Text, peerDirection :: Text}

instance FromJSON PoolMirroring where
  parseJSON = withObject "pool mirroring" $ \o -> PoolMirroring <$> o .: "mode" <*> o .: "peers"

instance FromJSON MirrorPeer where
  parseJSON = withObject "mirroring peer" $ \o -> MirrorPeer <$> o .: "client" <*> o .: "direction"

-- A filesystem's peer: the client of it that the mirror is, and its
-- filesystem.
data FsPeer = FsPeer {fsPeerClient :: Text, fsPeerFs :: Name}

instance FromJSON FsPeer where
  parseJSON = withObject "filesystem peer" $ \o -> FsPeer <$> o .: "client" <*> o .: "fs"

-- An image's size in bytes.
data Image = Image {imageNamespace :: Maybe Name, imageName :: Name, size :: Integer, features :: [Name], imageSnapshots :: [Snapshot], imageParent :: Maybe Parent, imageMirroring :: Maybe Text}

-- An image's snapshot, and whether it is protected from removal.
data Snapshot = Snapshot {snapshotName :: Name, snapshotProtected :: Bool}

instance FromJSON Snapshot where
  parseJSON = withObject "snapshot" $ \o -> Snapshot <$> o .: "name" <*> o .: "protected"

-- The snapshot that an image is a clone of.
data Parent = Parent {parentPool :: Name, parentNamespace :: Maybe Name, parentImage :: Name, parentSnapshot :: Name}

instance FromJSON Parent where
  parseJSON = withObject "parent" $ \o -> Parent <$> o .: "pool" <*> o .:? "namespace" <*> o .: "image" <*> o .: "snapshot"

instance FromJSON Filesystem where
  parseJSON = withObject "filesystem" $ \o -> Filesystem <$> o .: "metadata_pool" <*> o .: "data_pools" <*> o .: "properties" <*> o .: "subvolume_groups" <*> o .: "subvolumes" <*> o .:? "mirroring"

instance FromJSON RbdPool where
  parseJSON = withObject "RBD pool" $ \o -> RbdPool <$> o .: "namespaces" <*> o .: "images" <*> o .:? "mirroring"

instance FromJSON Image where
  parseJSON = withObject "image" $ \o -> do
    bytes <- o .: "size"
    unless (bytes > (0 :: Integer)) $ fail "an image has a size"
    Image <$> o .:? "namespace" <*> o .: "name" <*> pure bytes <*> o .: "features" <*> o .: "snapshots" <*> o .:? "parent" <*> o .:? "mirroring"

data RgwUser = RgwUser
  { displayName :: Text,
    email :: Maybe Text,
    maxBuckets :: Maybe Integer,
    userQuota :: Maybe Limits,
    bucketQuota :: Maybe Limits,
    -- The ID of the account that the user is of, and whether it is the
    -- account's root.
    userAccount :: Maybe Text,
    userRoot :: Bool,
    -- Whether the user is a system user, which the zones sync as.
    userSystem :: Bool
  }

instance FromJSON RgwUser where
  parseJSON = withObject "gateway user" $ \o -> RgwUser <$> o .: "display_name" <*> o .:? "email" <*> o .:? "max_buckets" <*> o .:? "user_quota" <*> o .:? "bucket_quota" <*> o .:? "account" <*> o .:? "account_root" .!= False <*> o .:? "system" .!= False

-- An S3 secret key: text that JSON and a command's argument hold as it is.
newtype SecretKey = SecretKey Text
  deriving (Eq)

secretKeyText :: SecretKey -> Text
secretKeyText (SecretKey k) = k

instance FromJSON SecretKey where
  parseJSON = withText "secret key" $ \raw ->
    if not (T.null raw) && T.length raw <= 256 && T.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ("+/=_-" :: String)) raw
      then pure (SecretKey raw)
      else fail "not a secret key of letters, digits and +/=_-"

-- What the declaration keeps secret: the entities with their keys, and the
-- gateway users' secret keys by their access keys.
-- The zone's system key's secret, when it has one.
data Secrets = Secrets {granted :: Map Name Granted, rgwKeys :: Map Name (Map Name SecretKey), dashboardHashes :: Map Name Text, systemSecret :: Maybe SecretKey}

instance FromJSON Secrets where
  parseJSON = withObject "secrets" $ \o -> Secrets <$> o .: "entities" <*> o .: "rgw" <*> o .:? "dashboard" .!= M.empty <*> o .:? "rgw_system"

-- A cephx key: base64 text, which a keyring holds as it is.
newtype Key = Key Text
  deriving (Eq)

keyText :: Key -> Text
keyText (Key k) = k

instance FromJSON Key where
  parseJSON = withText "cephx key" $ \raw ->
    if not (T.null raw) && T.length raw <= 128 && T.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ("+/=" :: String)) raw
      then pure (Key raw)
      else fail "not a cephx key"

-- An entity's key and capabilities.
data Granted = Granted {key :: Key, caps :: Map Name Text}

instance FromJSON Granted where
  parseJSON = withObject "entity" $ \o -> Granted <$> o .: "key" <*> o .: "caps"

instance FromJSON PoolType where
  parseJSON = withText "pool type" $ \raw -> case raw of
    "replicated" -> pure Replicated
    "erasure" -> pure Erasure
    _ -> fail "not a pool type"

instance FromJSON Pool where
  parseJSON = withObject "pool" $ \o ->
    Pool <$> o .: "type" <*> o .:? "erasure_code_profile" <*> o .: "application" <*> o .: "quota" <*> o .: "properties"

instance FromJSON Declared where
  parseJSON = withObject "declared cluster" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "a declaration of another version"
    Declared
      <$> o .: "conf"
      <*> o .: "keyring"
      <*> o .:? "control"
      <*> o .: "fsid"
      <*> o .: "admin"
      <*> o .: "auth"
      <*> o .: "lease"
      <*> o .: "status"
      <*> o .: "check"
      <*> o .: "mons"
      <*> o .: "crush_rules"
      <*> o .: "erasure_code_profiles"
      <*> o .: "osds"
      <*> o .: "config"
      <*> o .: "modules"
      <*> o .: "pools"
      <*> o .:? "existing_pool_properties" .!= M.empty
      <*> o .: "fs"
      <*> o .: "rbd"
      <*> o .: "rgw_users"
      <*> o .: "rgw_accounts"
      <*> o .: "rgw_roles"
      <*> o .: "rgw_buckets"
      <*> o .:? "rgw_endpoint"
      <*> o .:? "rgw_site"
      <*> (M.fromList <$> (o .: "rosters" >>= mapM roster))
      <*> o .:? "dashboard"
      <*> o .: "entities"
      <*> o .: "access_keys"

data OsdSlot = OsdSlot {osdUuid :: Text, osdOut :: Bool, osdClass :: Maybe Text}

instance FromJSON OsdSlot where
  parseJSON = withObject "OSD" $ \o -> do
    found <- o .: "uuid"
    if T.length found == 36 && T.all (\c -> isDigit c || c `elem` ("abcdef-" :: String)) found
      then OsdSlot found <$> o .: "out" <*> o .:? "device_class"
      else fail "not a UUID"

-- Once this machine's monitor has its ID, when the mesh assigns it.
readDeclared :: FilePath -> IO Declared
readDeclared path = do
  declaration <- readJson path
  case control declaration of
    Nothing -> pure declaration
    Just (ControlStore file stores) -> do
      member <- awaiting 1 (assigned (fsid declaration) workloadName file)
      pure $
        if member `elem` mons declaration
          then declaration {keyring = stores </> nameString member </> "keyring"}
          else declaration

-- The file is one line, with each secret written into it as its own file
-- has it. A line break in it is a secret's, as of a key whose file ends
-- with one, and no part of the key: taken out, as Ceph reads a keyring.
readSecrets :: Declared -> IO Secrets
readSecrets declared = BS.readFile (auth declared) >>= decodeJson (auth declared) . BC.filter (`notElem` ("\r\n" :: String))

-- A CRUSH rule. A replicated one: where it starts in the CRUSH tree, the
-- kind of bucket that separates replicas, and the class of devices that it
-- takes. Or the rule of an erasure code profile. Or one of its own steps,
-- in the language of the CRUSH map, with its type there.
data CrushRule
  = CrushRule {root :: Name, failureDomain :: Name, deviceClass :: Maybe Name}
  | ProfileRule Name
  | StepsRule Text [Text]

instance FromJSON CrushRule where
  parseJSON = withObject "CRUSH rule" $ \o -> do
    profile' <- o .:? "erasure_code_profile"
    steps <- o .:? "steps"
    case (profile', steps) of
      (Just named, _) -> pure (ProfileRule named)
      (_, Just listed) -> StepsRule <$> o .: "type" <*> pure listed
      _ -> CrushRule <$> o .: "root" <*> o .: "failure_domain" <*> o .:? "device_class"

-- A quota, in bytes and objects; what it does not name is left as it is.
data Limits = Limits {maxBytes :: Maybe Integer, maxObjects :: Maybe Integer}

instance FromJSON Limits where
  parseJSON = withObject "quota" $ \o -> Limits <$> o .:? "max_bytes" <*> o .:? "max_objects"

-- A filesystem's subvolume, in a group or in none.
data Subvolume = Subvolume {subvolumeGroup :: Maybe Name, subvolumeName :: Name, subvolumeSize :: Maybe Integer, isolated :: Bool}

instance FromJSON Subvolume where
  parseJSON = withObject "subvolume" $ \o -> Subvolume <$> o .:? "group" <*> o .: "name" <*> o .:? "size" <*> o .: "namespace_isolated"

-- The gateways' realm, with its zone group and zone: each with what the
-- declaration sets in it, in the shape in which the gateway tells it.
data Site = Site
  { siteRealm :: Name,
    zonegroup :: Name,
    zonegroupSettings :: Value,
    zone :: Name,
    zoneSettings :: Value,
    -- Where the zone's gateways serve, for the other zones.
    zoneEndpoints :: [Text],
    -- The access key of the zone's system key, as which the zones sync.
    systemAccess :: Maybe Text,
    -- Where the realm's master zone serves, for a zone that is not it.
    siteMaster :: Maybe Text
  }

instance FromJSON Site where
  parseJSON = withObject "gateway site" $ \o -> do
    group <- o .: "zonegroup"
    zone' <- o .: "zone"
    Site <$> o .: "realm" <*> group .: "name" <*> group .: "settings" <*> zone' .: "name" <*> zone' .: "settings" <*> zone' .: "endpoints" <*> zone' .:? "system_access" <*> o .:? "master"

-- A list that a service of the cluster keeps, of entries that it takes and
-- drops one by one: a directory's snapshot schedules in a filesystem, each a
-- period and maybe its start; the directory's retention, one entry as
-- `24h7d`; the directories whose snapshots a filesystem mirrors; the
-- schedules of the snapshots that RBD mirrors take of a pool's images; the
-- managed policies of a user of the gateway, each by
-- its ARN; and the schedules by which RBD empties the trash of a pool or of
-- one of its namespaces, named as `pool/` and `pool/namespace/`.
data Roster
  = SnapSchedules Name Text
  | SnapRetention Name Text
  | TrashPurge Text
  | MirrorSchedules Text
  | MirrorDirectories Name
  | UserPolicies Name
  deriving (Eq, Ord)

roster :: Value -> Parser (Roster, [Text])
roster = withObject "list" $ \o -> do
  kind <- o .: "kind" :: Parser Text
  entries <- o .: "entries"
  case kind of
    "snap_schedules" -> (\fs path -> (SnapSchedules fs path, entries)) <$> o .: "fs" <*> o .: "path"
    "snap_retention" -> (\fs path -> (SnapRetention fs path, entries)) <$> o .: "fs" <*> o .: "path"
    "trash_purge" -> (\spec -> (TrashPurge spec, map period entries)) <$> o .: "spec"
    "mirror_schedules" -> (\spec -> (MirrorSchedules spec, map period entries)) <$> o .: "spec"
    "mirror_directories" -> (\fs -> (MirrorDirectories fs, entries)) <$> o .: "fs"
    "user_policies" -> (\uid -> (UserPolicies uid, entries)) <$> o .: "uid"
    _ -> fail "not a kind of list"
  where
    -- RBD tells a period in the largest unit that holds it: `24h` as `1d`.
    period entry = case T.breakOn " " entry of
      (interval, start) | Right (n, unit) <- decimal interval, Just minutes <- (* (n :: Integer)) <$> lookup unit [("m", 1), ("h", 60), ("d", 1440)] -> shownPeriod minutes <> start
      _ -> entry
    shownPeriod minutes
      | minutes `mod` 1440 == 0 = T.pack (show (minutes `div` 1440)) <> "d"
      | minutes `mod` 60 == 0 = T.pack (show (minutes `div` 60)) <> "h"
      | otherwise = T.pack (show minutes) <> "m"

-- The dashboard: its users, and the files of its certificate and key.
data Dashboard = Dashboard {dashboardUsers :: Map Name DashboardUser, dashboardCert :: Maybe FilePath, dashboardKey :: Maybe FilePath}

instance FromJSON Dashboard where
  parseJSON = withObject "dashboard" $ \o -> Dashboard <$> o .: "users" <*> o .:? "cert" <*> o .:? "key"

-- A user of the dashboard; its password's hash is with the secrets.
data DashboardUser = DashboardUser {userRoles :: [Name], userEnabled :: Bool, userName :: Maybe Text, userEmail :: Maybe Text}

instance FromJSON DashboardUser where
  parseJSON = withObject "dashboard user" $ \o -> DashboardUser <$> o .: "roles" <*> o .: "enabled" <*> o .:? "name" <*> o .:? "email"

-- An account of the gateway: its name, its address, and its limits, as
-- `max_users`.
data RgwAccount = RgwAccount {accountTitle :: Text, accountMail :: Maybe Text, accountLimits :: Map Text Integer}

instance FromJSON RgwAccount where
  parseJSON = withObject "gateway account" $ \o -> RgwAccount <$> o .: "name" <*> o .:? "email" <*> o .: "limits"

-- A role of the gateway, of an account's ID or of none: who may take it,
-- for how long, and what its own policies allow.
data RgwRole = RgwRole {roleName :: Name, roleAccount :: Maybe Text, rolePath :: Text, roleTrust :: Value, roleSession :: Maybe Integer, roleInline :: Map Text Value}

instance FromJSON RgwRole where
  parseJSON = withObject "gateway role" $ \o -> RgwRole <$> o .: "name" <*> o .:? "account" <*> o .: "path" <*> o .: "assume_role_policy" <*> o .:? "max_session_duration" <*> o .: "policies"

-- A bucket of the gateway: the user that it is of, whether it keeps the
-- versions of its objects, and its policy.
data RgwBucket = RgwBucket {bucketOwner :: Name, bucketVersioning :: Maybe Bool, bucketPolicy :: Maybe Value}

instance FromJSON RgwBucket where
  parseJSON = withObject "bucket" $ \o -> RgwBucket <$> o .: "owner" <*> o .:? "versioning" <*> o .:? "policy"
