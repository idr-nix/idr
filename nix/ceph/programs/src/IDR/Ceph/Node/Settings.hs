{-# LANGUAGE OverloadedStrings #-}

-- What the service module tells the programs of a machine (node.json).
module IDR.Ceph.Node.Settings
  ( Settings (..),
    MonSettings (..),
    Placement (..),
    readDaemonSettings,
    readHostSettings,
    RollSettings (..),
    TurnSettings (..),
    KeySettings (..),
    Daemon (..),
    Disk (..),
    Allocation (..),
    Storage (..),
    disk,
    daemonDirectory,
    principal,
    Sealed (..),
    block,
    daemonName,
    daemonRuntime,
    readSettings,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Ceph.Mesh (assigned, workloadName)
import IDR.Ceph.Types
import IDR.Common.State (readJson)
import System.FilePath ((</>))

data Settings = Settings
  { fsid :: Text,
    -- The service's state directory.
    state :: FilePath,
    -- ceph.conf's part from the configuration.
    static :: FilePath,
    -- Whether that part holds secret values, for its readers alone.
    privateConfig :: Bool,
    -- ceph.conf, which the agent writes.
    conf :: FilePath,
    -- The agent's runtime directory; a daemon's has its name after a dash.
    runtime :: FilePath,
    mons :: MonSettings,
    control :: Maybe Placement,
    lock :: RollSettings,
    -- Where the machines tell each other the key of the monitors that each
    -- has been given; a client has none.
    keys :: Maybe KeySettings,
    -- Root's directory for proposals to the mesh.
    stage :: FilePath,
    -- Where root writes a proposal before the mesh takes it: on the same
    -- filesystem as the proposals.
    drafts :: FilePath,
    -- Whether the machine's daemons get the workload's address.
    addresses :: Bool,
    daemons :: [Daemon],
    -- The service's other units that run beside its daemons.
    others :: [String]
  }

data MonSettings = MonSettings
  { declared :: [Name],
    local :: [Name],
    -- The monitors' addresses as the workload reads them.
    value :: FilePath,
    -- The same value, and where to propose it, on the host.
    stored :: FilePath,
    proposal :: FilePath,
    monKeyring :: Maybe FilePath
  }

data Placement = Placement
  { controlValue :: FilePath,
    controlStored :: FilePath,
    controlProposal :: FilePath,
    controlInstance :: FilePath,
    managers :: M.Map Name FilePath,
    autoMds :: [Name]
  }

instance FromJSON Placement where
  parseJSON = withObject "automatic control" $ \o ->
    Placement <$> o .: "value" <*> o .: "stored" <*> o .: "proposal" <*> o .: "instance" <*> o .: "managers" <*> o .:? "autoMds" .!= []

data RollSettings = RollSettings {lockStored :: FilePath, lockProposal :: FilePath, meshTurn :: Maybe TurnSettings}

-- The turn belongs to the main workload; its root controller keeps this
-- daemon restart across a restart of the controller itself.
data TurnSettings = TurnSettings {turnWorkload :: String, turnJournal :: FilePath}

data Daemon = Daemon
  { kind :: Kind,
    name :: Name,
    localId :: Name,
    unit :: String,
    -- Changes when the daemon is to restart.
    generation :: Text,
    -- Per-ID settings of a unit whose ID is assigned at runtime.
    sections :: M.Map Text Text,
    keyring :: FilePath,
    storage :: Storage
  }

data Storage = NoDisk | Numbered Disk | Automatic Allocation

disk :: Daemon -> Maybe Disk
disk daemon = case storage daemon of
  Numbered d -> Just d
  _ -> Nothing

data Allocation = Allocation {targetDevice :: FilePath, reserved :: [Name], meshHost :: Bool}

instance FromJSON Allocation where
  parseJSON = withObject "automatic OSD" $ \o -> Allocation <$> o .: "device" <*> o .: "reserved" <*> o .: "meshHost"

-- An OSD's devices. With `sealed`, its data is on a LUKS volume of `device`.
data Disk = Disk {device :: FilePath, db :: Maybe FilePath, wal :: Maybe FilePath, uuid :: Text, sealed :: Maybe Sealed}

-- The volume's name, the file with its key, and the file with the key that
-- it had before, while that is being replaced.
data Sealed = Sealed {volume :: Name, volumeKey :: FilePath, formerKey :: Maybe FilePath}

instance FromJSON Sealed where
  parseJSON = withObject "encryption" $ \o -> Sealed <$> o .: "name" <*> o .: "key" <*> o .:? "previous"

-- The device that holds the OSD's data.
block :: Disk -> FilePath
block disk' = maybe (device disk') (\s -> "/dev/mapper/" ++ nameString (volume s)) (sealed disk')

instance FromJSON Settings where
  parseJSON = withObject "node settings" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "node settings of another version"
    Settings <$> o .: "fsid" <*> o .: "state" <*> o .: "static" <*> o .:? "private_config" .!= False <*> o .: "conf" <*> o .: "runtime" <*> o .: "mons" <*> o .:? "control" <*> o .: "roll" <*> o .:? "keys" <*> o .: "stage" <*> (o .:? "drafts" .!= "/var/lib/idr-mesh/drafts") <*> o .: "addresses" <*> o .: "daemons" <*> o .: "units"

instance FromJSON MonSettings where
  parseJSON = withObject "monitor settings" $ \o ->
    MonSettings <$> o .: "declared" <*> o .: "local" <*> o .: "value" <*> o .: "stored" <*> o .: "proposal" <*> o .:? "keyring"

instance FromJSON RollSettings where
  parseJSON = withObject "roll settings" $ \o -> RollSettings <$> o .: "stored" <*> o .: "proposal" <*> o .:? "turn"

instance FromJSON TurnSettings where
  parseJSON = withObject "mesh turn" $ \o -> TurnSettings <$> o .: "workload" <*> o .: "journal"

instance FromJSON Daemon where
  parseJSON = withObject "daemon" $ \o -> do
    kind' <- o .: "kind"
    devices <- case kind' of
      Osd -> do
        allocate <- o .:? "allocate"
        case allocate of
          Just request -> pure (Automatic request)
          Nothing -> Numbered <$> (Disk <$> o .: "device" <*> o .:? "db" <*> o .:? "wal" <*> o .: "uuid" <*> o .:? "encryption")
      _ -> pure NoDisk
    identifier <- o .: "id"
    Daemon kind' identifier identifier <$> o .: "unit" <*> o .: "generation" <*> o .:? "sections" .!= M.empty <*> o .: "keyring" <*> pure devices

-- As Ceph names the daemon: `osd.0`.
daemonName :: Daemon -> String
daemonName daemon = T.unpack (kindText (kind daemon)) ++ "." ++ nameString (name daemon)

principal :: Daemon -> String
principal daemon = case storage daemon of
  Automatic _ -> "client.bootstrap-osd"
  _ -> T.unpack (entityText (entityOf (kind daemon) (name daemon)))

daemonDirectory :: Settings -> Daemon -> FilePath
daemonDirectory settings daemon = state settings </> T.unpack (kindText (kind daemon)) </> nameString (name daemon)

-- The daemon's runtime directory, with its admin socket.
daemonRuntime :: Settings -> Daemon -> FilePath
daemonRuntime settings daemon = runtime settings ++ "-" ++ daemonName daemon {name = localId daemon}

readSettings :: FilePath -> IO Settings
readSettings = readJson

-- Unit names and runtime directories stay local. Ceph, the monitor store
-- and the rolling controller all use the ID committed by the mesh.
-- Until the mesh has assigned an ID, what that waits for.
resolve :: (Placement -> FilePath) -> (Placement -> FilePath) -> Settings -> IO (Either String Settings)
resolve identity view settings = case control settings of
  Nothing -> pure (Right settings)
  Just placement -> fmap as <$> assigned (fsid settings) (identity placement) (view placement)
    where
      as member = settings {mons = (mons settings) {local = [member]}, daemons = concatMap (choose member) (daemons settings)}
      choose member d = case kind d of
        Mon -> [d {name = member}]
        Mgr -> [d {name = member, keyring = key} | Just key <- [M.lookup member (managers placement)]]
        Mds | name d `elem` autoMds placement -> [d | name d == member]
        _ -> [d]

readDaemonSettings :: FilePath -> IO (Either String Settings)
readDaemonSettings path = readSettings path >>= resolve (const workloadName) controlValue

readHostSettings :: FilePath -> IO (Either String Settings)
readHostSettings path = readSettings path >>= resolve controlInstance controlStored

-- The shared value of the monitors' keys: as the workload reads it, and as
-- root reads and proposes it on the host.
data KeySettings = KeySettings {keysValue :: FilePath, keysStored :: FilePath, keysProposal :: FilePath}

instance FromJSON KeySettings where
  parseJSON = withObject "key settings" $ \o -> KeySettings <$> o .: "value" <*> o .: "stored" <*> o .: "proposal"
