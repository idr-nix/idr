{-# LANGUAGE OverloadedStrings #-}

-- A worker's settings from its Nix declaration, and the files the runtime
-- keeps for it under /run/idr-kubernetes-runtime.
module IDR.Worker.Settings
  ( Settings (..),
    Owned (..),
    Bind (..),
    View (..),
    Role (..),
    readSettings,
    runtimeRoot,
    runtimeDir,
    descriptionFile,
    runtimeFile,
    pinFile,
    pinOf,
    idsFile,
    Ids (..),
    readIds,
    writeIds,
    workerRoot,
    kubeletFirst,
    reservedSlots,
  )
where

import Control.Monad (when)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (Durability (..), privateFile, write)
import IDR.Common.State (encodeState, readState)
import IDR.Worker.Ranges
import System.FilePath ((</>))

-- A directory the worker prepares: for its root, or for host root inside
-- a directory of the worker. A reset one starts empty after a change of
-- isolation, instead of keeping what the other root left there.
data Owned = Owned {ownedPath :: FilePath, ownedMode :: Int, recursive :: Bool, hostRoot :: Bool, reset :: Bool}

instance FromJSON Owned where
  parseJSON = withObject "owned" $ \o ->
    Owned <$> o .: "path" <*> o .: "mode" <*> o .:? "recursive" .!= False <*> o .:? "hostRoot" .!= False <*> o .:? "reset" .!= False

-- A host directory or file attached in the worker's mount namespace. A
-- shared one lets the worker's Pods pass mounts on to each other.
data Bind = Bind {bindSource :: FilePath, bindTarget :: FilePath, bindRecursive :: Bool, bindReadOnly :: Bool, bindShared :: Bool}

instance FromJSON Bind where
  parseJSON = withObject "bind" $ \o ->
    Bind <$> o .: "source" <*> o .: "target" <*> o .:? "recursive" .!= True <*> o .:? "readOnly" .!= False <*> o .:? "shared" .!= False

-- A host directory that each Pod slot sees through an ID mapping. A
-- worker mapping shows files of the worker's own IDs with the same IDs in
-- the Pod; a host mapping shows files of host IDs 0–65535 that way.
data View = View {viewName :: Text, viewSource :: FilePath, viewPath :: FilePath, hostMapping :: Bool, writable :: Bool}

instance FromJSON View where
  parseJSON = withObject "view" $ \o -> do
    mapping <- o .: "mapping"
    host <- case mapping :: Text of
      "worker" -> pure False
      "host" -> pure True
      _ -> fail "mapping is worker or host"
    View <$> o .: "name" <*> o .: "source" <*> o .: "path" <*> pure host <*> o .: "writable"

instance ToJSON View where
  toJSON v = object ["name" .= viewName v, "path" .= viewPath v, "writable" .= writable v, "mapping" .= (if hostMapping v then "host" else "worker" :: Text)]

-- What a launcher prepares before it enters the worker.
-- With a cgroup, the program runs in a subgroup of it that has the role's
-- name, and the worker's root manages the whole cgroup: that of a unit which
-- systemd delegates and never starts a process in while it is in use.
data Role = Role {roleOwned :: [Owned], roleCgroup :: Maybe FilePath}

instance FromJSON Role where
  parseJSON = withObject "role" $ \o -> do
    entries <- o .:? "owned" .!= []
    when (any reset entries) $ fail "a launcher prepares its directories while Pods run, so none of them can be reset"
    Role entries <$> o .:? "cgroup"

data Settings = Settings
  { unit :: Text,
    isolation :: Text,
    transport :: Text,
    machine :: FilePath,
    identityFile :: FilePath,
    maxPods :: Maybe Integer,
    slots :: Integer,
    units :: [Text],
    paths :: [FilePath],
    devices :: FilePath,
    kubelet :: Value,
    cri :: Value,
    cni :: Value,
    owned :: [Owned],
    binds :: [Bind],
    views :: [View],
    roles :: Map Text Role,
    kubeletRoot :: FilePath,
    initProgram :: FilePath
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o ->
    Settings
      <$> o .: "unit"
      <*> o .: "isolation"
      <*> o .: "transport"
      <*> o .: "machine"
      <*> o .: "identityFile"
      <*> o .:? "maxPods"
      <*> o .: "slots"
      <*> o .: "units"
      <*> o .: "paths"
      <*> o .: "devices"
      <*> o .: "kubelet"
      <*> o .: "cri"
      <*> o .: "cni"
      <*> o .:? "owned" .!= []
      <*> o .:? "binds" .!= []
      <*> o .:? "views" .!= []
      <*> o .:? "roles" .!= mempty
      <*> o .: "kubeletRoot"
      <*> o .: "initProgram"

readSettings :: FilePath -> IO Settings
readSettings path = BS.readFile path >>= either (fail . ((path ++ ": ") ++)) pure . eitherDecodeStrict'

runtimeRoot :: FilePath
runtimeRoot = "/run/idr-kubernetes-runtime"

runtimeDir :: Settings -> FilePath
runtimeDir s = runtimeRoot </> T.unpack (unit s)

descriptionFile :: Settings -> FilePath
descriptionFile = runtimeFile . unit

runtimeFile :: Text -> FilePath
runtimeFile name = runtimeRoot </> (T.unpack name ++ ".json")

pinFile :: Settings -> String -> FilePath
pinFile = pinOf . unit

pinOf :: Text -> String -> FilePath
pinOf name kind = runtimeRoot </> T.unpack name </> "ns" </> kind

idsFile :: Settings -> FilePath
idsFile s = runtimeDir s </> "ids.json"

-- The reservation as the worker uses it in this boot.
data Ids = Ids {segments :: [Segment], configured :: Integer, userNamespace :: Bool}

instance FromJSON Ids where
  parseJSON = withObject "ids" $ \o -> Ids <$> o .: "segments" <*> o .: "configured" <*> o .: "userNamespace"

instance ToJSON Ids where
  toJSON i = object ["segments" .= segments i, "configured" .= configured i, "userNamespace" .= userNamespace i]

readIds :: Settings -> IO Ids
readIds s = readState 1 (idsFile s) >>= maybe (fail ("missing " ++ idsFile s ++ "; start " ++ T.unpack (unit s) ++ "-ids.service first")) pure

writeIds :: Settings -> Ids -> IO ()
writeIds s ids = do
  file <- privateFile (idsFile s)
  write Atomic (Just 0o644) file (encodeState 1 ids)

-- Host UID and GID of the worker's root: 0 without a user namespace.
workerRoot :: Ids -> Integer
workerRoot ids
  | userNamespace ids = case segments ids of
      s : _ -> host s
      [] -> 0
  | otherwise = 0

-- First ID of slot 0 as kubelet sees it.
kubeletFirst :: Ids -> Integer
kubeletFirst ids
  | userNamespace ids = slotSize
  | otherwise = case segments ids of
      s : _ -> host s + slotSize
      [] -> slotSize

-- Slots that the reservation holds, beyond the worker's own range.
reservedSlots :: Ids -> Integer
reservedSlots ids = sum (map size (segments ids)) `div` slotSize - 1
