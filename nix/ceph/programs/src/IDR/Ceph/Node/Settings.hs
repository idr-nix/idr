{-# LANGUAGE OverloadedStrings #-}

-- What the service module tells the programs of a machine (node.json).
module IDR.Ceph.Node.Settings
  ( Settings (..),
    MonSettings (..),
    RollSettings (..),
    TurnSettings (..),
    KeySettings (..),
    Daemon (..),
    Disk (..),
    Sealed (..),
    block,
    daemonName,
    daemonRuntime,
    readSettings,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Ceph.Types
import IDR.Common.State (readJson)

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

data RollSettings = RollSettings {lockStored :: FilePath, lockProposal :: FilePath, meshTurn :: Maybe TurnSettings}

-- The turn belongs to the main workload; its root controller keeps this
-- daemon restart across a restart of the controller itself.
data TurnSettings = TurnSettings {turnWorkload :: String, turnJournal :: FilePath}

data Daemon = Daemon
  { kind :: Kind,
    name :: Name,
    unit :: String,
    -- Changes when the daemon is to restart.
    generation :: Text,
    keyring :: FilePath,
    disk :: Maybe Disk
  }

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
    Settings <$> o .: "fsid" <*> o .: "state" <*> o .: "static" <*> o .:? "private_config" .!= False <*> o .: "conf" <*> o .: "runtime" <*> o .: "mons" <*> o .: "roll" <*> o .:? "keys" <*> o .: "stage" <*> (o .:? "drafts" .!= "/var/lib/idr-mesh/drafts") <*> o .: "addresses" <*> o .: "daemons" <*> o .: "units"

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
    disk' <- case kind' of
      Osd -> Just <$> (Disk <$> o .: "device" <*> o .:? "db" <*> o .:? "wal" <*> o .: "uuid" <*> o .:? "encryption")
      _ -> pure Nothing
    Daemon kind' <$> o .: "id" <*> o .: "unit" <*> o .: "generation" <*> o .: "keyring" <*> pure disk'

-- As Ceph names the daemon: `osd.0`.
daemonName :: Daemon -> String
daemonName daemon = T.unpack (kindText (kind daemon)) ++ "." ++ nameString (name daemon)

-- The daemon's runtime directory, with its admin socket.
daemonRuntime :: Settings -> Daemon -> FilePath
daemonRuntime settings daemon = runtime settings ++ "-" ++ daemonName daemon

readSettings :: FilePath -> IO Settings
readSettings = readJson

-- The shared value of the monitors' keys: as the workload reads it, and as
-- root reads and proposes it on the host.
data KeySettings = KeySettings {keysValue :: FilePath, keysStored :: FilePath, keysProposal :: FilePath}

instance FromJSON KeySettings where
  parseJSON = withObject "key settings" $ \o -> KeySettings <$> o .: "value" <*> o .: "stored" <*> o .: "proposal"
