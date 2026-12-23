{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- What a cluster's machines share through the mesh: the monitors' addresses,
-- and the workload's own address. And how the programs wait for it, and for
-- the cluster.
module IDR.Ceph.Mesh
  ( Mons (..),
    Keys (..),
    known,
    Control (..),
    instanceName,
    assigned,
    workloadName,
    monHost,
    Shared (..),
    readShared,
    propose,
    ownAddress,
    pause,
    awaiting,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, when)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.IP (IP (IPv6))
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Ceph.Types
import IDR.Common.File (Private, handOff, readOptionalFile)
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (Proposal (Proposal), Revision, Stored (Stored))
import IDR.Common.State qualified as State
import IDR.Netlink qualified as NL

-- A monitor ID stays with its mesh instance, even while the instance
-- is away or the ID has left the monitor map.
data Control = Control Text (Map Name Name)

instance FromJSON Control where
  parseJSON = withObject "Ceph control nodes" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "Unknown Ceph control version"
    owners <- o .: "owners"
    let valid n = T.length (nameText n) <= 40 && T.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c == '_' || c == '-') (nameText n)
    unless (all valid (M.keys owners) && length (nub (M.elems owners)) == M.size owners) $ fail "Invalid Ceph control assignments"
    Control <$> o .: "fsid" <*> pure owners

instance ToJSON Control where
  toJSON (Control cluster owners) = object ["version" .= (1 :: Int), "fsid" .= cluster, "owners" .= owners]

instanceName :: FilePath -> IO Name
instanceName path = do
  result <- State.readHeld 1 parseJSON path
  case result of
    State.Held n -> pure n
    _ -> fail "Missing mesh instance name"

workloadName :: FilePath
workloadName = "/run/idr-mesh/host/instance.json"

-- The monitor ID that the mesh keeps for the instance, or what it still
-- waits for.
assigned :: Text -> FilePath -> FilePath -> IO (Either String Name)
assigned expected source file = do
  owner <- instanceName source
  found <- readShared file
  case found of
    Set _ (Control cluster owners)
      | cluster /= expected -> fail "The mesh has the monitor IDs of a cluster with another FSID"
      | [member] <- M.keys (M.filter (== owner) owners) -> pure (Right member)
    Other _ -> fail "Invalid Ceph control assignments"
    _ -> pure (Left ("the mesh to assign a monitor ID to " ++ nameString owner))

-- {"mons": {"a": "fdb4:…"}}: the mesh address of each monitor.
newtype Mons = Mons (Map Name Address)
  deriving (Eq)

instance FromJSON Mons where
  parseJSON = withObject "monitors" $ \o -> Mons <$> o .: "mons"

instance ToJSON Mons where
  toJSON (Mons mons) = object ["mons" .= mons]

-- The declared monitors whose addresses are known, in their declared order.
known :: [Name] -> Mons -> [(Name, Address)]
known declared (Mons mons) = mapMaybe (\name -> (,) name <$> M.lookup name mons) declared

-- ceph.conf's mon_host: messenger v2 only, on its port.
monHost :: [Address] -> Text
monHost addresses = T.intercalate "," ["[v2:[" <> addressText a <> "]:3300]" | a <- addresses]

-- A shared value as the mesh stores it: none, one of this format, or
-- something else, which a proposal may replace.
data Shared a = Unset | Set Revision a | Other Revision

readShared :: (FromJSON a) => FilePath -> IO (Shared a)
readShared path = do
  bytes <- readOptionalFile path
  pure $ case bytes of
    Nothing -> Unset
    Just raw -> case eitherDecodeStrict' raw of
      Right (Stored revision value) -> maybe (Other revision) (Set revision) (parseMaybe parseJSON value)
      -- A file of another version reads as no file.
      Left _ -> Unset

-- Proposes a value in place of the one at the revision, or as the first.
-- The mesh stores it only if that is still so.
propose :: (ToJSON a) => Private -> FilePath -> Maybe Revision -> a -> IO ()
propose stage target replaces value =
  handOff stage 0o644 target (BL.toStrict (encode (Proposal replaces (toJSON value))))

-- The workload's address on the mesh.
ownAddress :: IO (Maybe Address)
ownAddress = do
  found <- NL.addressesOn "idr-mesh"
  pure (listToMaybe [a | item <- found, item.global, not item.tentative, IPv6 addr <- [item.local], Just a <- [parseAddress (T.pack (show addr))]])

pause :: Int -> IO ()
pause seconds = threadDelay (seconds * 1000000)

-- Waits for what another machine or unit provides, which is no failure:
-- tries every so many seconds until there is a result. Tells what it waits
-- for when that changes, and every five minutes.
awaiting :: Int -> IO (Either String a) -> IO a
awaiting seconds attempt = go Nothing
  where
    go told = do
      outcome <- attempt
      case outcome of
        Right found -> pure found
        Left reason -> do
          time <- getMonotonicTime
          let due = case told of
                Just (before, at) | before == reason -> time - at >= 300
                _ -> True
          when due $ logLine ("Waiting for " ++ reason)
          pause seconds
          go (if due then Just (reason, time) else told)

-- {"keys": {"a": "<hash>"}}: for each monitor, the hash of the key of the
-- monitors that its machine has been given.
newtype Keys = Keys (Map Name Text)
  deriving (Eq)

instance FromJSON Keys where
  parseJSON = withObject "monitor keys" $ \o -> Keys <$> o .: "keys"

instance ToJSON Keys where
  toJSON (Keys held) = object ["keys" .= held]
