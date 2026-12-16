{-# LANGUAGE DeriveAnyClass #-}

module Types where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), ToJSON)
import Data.ByteString.Char8 qualified as B
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.State (Held (..), readHeld)
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory, (</>))

data Driver = Host | VFIO deriving (Generic, FromJSON, ToJSON, Eq, Show)

data Change = NONE | RELOAD | RESTART deriving (Generic, FromJSON, ToJSON, Eq, Ord, Show)

data Loss = CONTINUE | STOP deriving (Generic, FromJSON, ToJSON, Eq, Show)

data Consumer = Consumer {unit, target :: String, private, filtered :: Bool, vfioMknod :: Maybe Bool}
  deriving (Generic, FromJSON, ToJSON, Eq, Ord, Show)

data Device = Device
  { address, owner, gid :: String,
    driver :: Driver,
    vendorId, deviceId :: Maybe String,
    bindOnlyDevices :: [String],
    deviceNodes :: Map FilePath String,
    required, managePermissions :: Bool,
    onChange :: Change,
    onLoss :: Loss,
    consumers :: [Consumer]
  }
  deriving (Generic, FromJSON, ToJSON, Eq, Show)

type Plan = Map String Device

data Access = Access
  { path, resolved, mode :: String,
    number, inode :: Integer,
    grant :: Maybe Integer
  }
  deriving (Generic, FromJSON, ToJSON, Eq, Ord, Show)

data Receipt = Receipt
  { plan :: Plan,
    access :: Map String [Access],
    stopped :: S.Set String,
    -- Units that run without a change that needs their restart. A state that
    -- an earlier release wrote lacks the field.
    deferred :: Maybe (S.Set String)
  }
  deriving (Generic, FromJSON, ToJSON, Eq, Show)

data Status = Missing | Mismatch | Blocked String | Incomplete String | Available [Access] deriving (Eq, Show)

type Inventory = Map String Status

stateDir, stateFile, pendingFile :: FilePath
stateDir = "/run/idr-pci"
stateFile = stateDir </> "state.json"
pendingFile = stateDir </> "pending.json"

load :: (FromJSON a) => FilePath -> IO (Maybe a)
load path =
  readHeld 1 parseJSON path >>= \case
    Held value -> pure (Just value)
    Absent -> pure Nothing
    Unusable reason -> fail (path ++ ": " ++ reason)

writeChanged :: FilePath -> B.ByteString -> IO Bool
writeChanged path content = do
  createDirectoryIfMissing True (takeDirectory path)
  old <- File.readOptionalFile path
  unless (old == Just content) $ do
    file <- File.privateFile path
    File.write File.Atomic (Just 0o644) file content
  pure (old /= Just content)

assigned :: Receipt -> String -> [(Device, [Access])]
assigned receipt unit = [(d, nodes) | (key, d) <- M.toList receipt.plan, any (\c -> c.unit == unit) d.consumers, Just nodes <- [M.lookup key receipt.access]]

units :: Plan -> [String]
units = S.toList . S.fromList . concatMap (map (.unit) . (.consumers)) . M.elems

functions :: Device -> [String]
functions d = d.address : d.bindOnlyDevices

passthrough :: Device -> Bool
passthrough d = d.driver == VFIO
