module Settings (Server (..), Group (..), Client (..), Endpoint (..), Hosts (..), Host (..), Fixed (..), load, readCredentials, monotonicMs) where

import Control.Monad (unless)
import Data.Aeson (FromJSON)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Generics (Generic)
import IDR.Common.File (readRegularFile)
import IDR.Common.State (readJson)
import Protocol
import System.Clock (Clock (Boottime), getTime, toNanoSecs)

data Server = Server
  { version :: Int,
    interface :: String,
    cluster :: Text,
    member :: Text,
    address :: String,
    privateKey :: FilePath,
    publicKey :: Text,
    port :: Int,
    registrationPort :: Int,
    groups :: Map Text Group,
    metrics :: Maybe FilePath
  }
  deriving (Generic, FromJSON)

data Group = Group
  { -- The current key first.
    secrets :: [FilePath],
    limit :: Integer,
    graceSeconds :: Integer,
    idleSeconds :: Integer
  }
  deriving (Generic, FromJSON)

data Client = Client
  { version :: Int,
    prefix :: String,
    -- Keyed by interface.
    endpoints :: Map String Endpoint,
    metrics :: Maybe FilePath
  }
  deriving (Generic, FromJSON)

data Endpoint = Endpoint
  { connection :: Text,
    cluster :: Text,
    member :: Text,
    group :: Text,
    address :: String,
    publicKey :: Text,
    port :: Int,
    registrationPort :: Int,
    secrets :: [FilePath]
  }
  deriving (Generic, FromJSON)

data Hosts = Hosts
  { version :: Int,
    interface :: String,
    -- The networks of machine connectivity's stable addresses.
    transport :: [String],
    peers :: [Host]
  }
  deriving (Generic, FromJSON)

data Host = Host
  { -- In machine connectivity's list.
    name :: Text,
    publicKey :: String,
    port :: Int,
    -- Of its members inside the tunnel.
    addresses :: [String],
    configured :: Maybe Fixed
  }
  deriving (Generic, FromJSON)

data Fixed = Fixed {host :: String, endpoint :: String}
  deriving (Generic, FromJSON)

load :: (FromJSON a) => (a -> Int) -> FilePath -> IO a
load found path = do
  settings <- readJson path
  unless (found settings == 1) $ fail "Unsupported configuration version"
  pure settings

-- Each with whether it is the current one. Outside a rotation, both files hold
-- the same key.
readCredentials :: [Text] -> Text -> [FilePath] -> IO (GroupId, [(Bool, Credential)])
readCredentials names server files = do
  key <- maybe (fail "Invalid WireGuard public key") pure (parseBase64 (TE.encodeUtf8 server))
  contents <- nub <$> mapM readRegularFile files
  let ident = groupId (map TE.encodeUtf8 names)
      label = T.unpack (T.intercalate "/" names)
  credentials <- mapM (either (fail . ((label ++ ": ") ++)) pure . credential ident key) contents
  pure (ident, zip (True : repeat False) credentials)

monotonicMs :: IO Integer
monotonicMs = (`div` 1000000) . toNanoSecs <$> getTime Boottime
