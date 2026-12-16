module IDR.Mesh.Etcd.Usage
  ( Usage (..),
    Meter,
    newMeter,
    count,
    usageOf,
    usageFile,
    usageVersion,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, modifyTVar', newTVarIO, readTVar)
import Data.Aeson (FromJSON, ToJSON)
import GHC.Generics (Generic)

-- What the agent asked of one etcd cluster since it started.
data Usage = Usage
  { newLogins, reusedLogins :: !Int,
    fullReads, incrementalReads, failedReads :: !Int,
    readRecords, readMicros :: !Int
  }
  deriving (Eq, Generic)

instance ToJSON Usage

instance FromJSON Usage

newtype Meter = Meter (TVar Usage)

newMeter :: IO Meter
newMeter = Meter <$> newTVarIO (Usage 0 0 0 0 0 0 0)

count :: Meter -> (Usage -> Usage) -> IO ()
count (Meter usage) = atomically . modifyTVar' usage

usageOf :: Meter -> STM Usage
usageOf (Meter usage) = readTVar usage

-- The usage of each cluster, by the prefix of its mesh.
usageFile :: FilePath
usageFile = "/run/idr-mesh-agent/etcd-usage.json"

-- See `encodeState`.
usageVersion :: Int
usageVersion = 1
