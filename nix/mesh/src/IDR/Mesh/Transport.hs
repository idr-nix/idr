{-# LANGUAGE OverloadedStrings #-}

-- The machine transport that idr-connectivity provides: each machine has an
-- identity, and an address that stays the same on whatever network it is.
-- Its advert tells other machines how to reach it. The mesh carries adverts
-- without interpreting them. Only netd needs the local transport prefix.
module IDR.Mesh.Transport
  ( Transport,
    Machine,
    identity,
    sameMachine,
    Ranges,
    ranges,
    alias,
    isStable,
    Selected (..),
    selectedReader,
    follow,
    saved,
    save,
    exportDirectory,
    exportFile,
    encodeExport,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (bracket)
import Control.Monad (forever, unless, void)
import Data.Aeson
import Data.ByteArray.Encoding (Base (Base16), convertFromBase, convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.IP (AddrRange, IP (..), IPv4, IPv6, isMatchedTo)
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Text.Encoding qualified as TE
import IDR.Mesh.Common (atomicWrite, decodeJson, describe, encodeState, logLine, optionalFile, readOptionalFile, readSaved, trySync)
import IDR.Mesh.Identity (lowerHex)
import IDR.Underlay.Transport qualified as Address
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (<.>), (</>))
import System.INotify (EventVariety (CloseWrite, DeleteSelf, MoveIn), addWatch, removeWatch, withINotify)
import System.Posix.Files (deviceID, fileID, getFileStatus, modificationTimeHiRes)
import System.Timeout (timeout)
import Text.Read (readMaybe)

newtype Machine = Machine ByteString deriving (Eq, Ord, Show)

instance ToJSON Machine where
  toJSON (Machine bytes) = String (TE.decodeUtf8 (convertToBase Base16 bytes))

instance FromJSON Machine where
  parseJSON = withText "machine identity" $ \ident -> do
    unless (lowerHex 64 ident) $ fail "Invalid machine identity"
    Machine <$> either fail pure (convertFromBase Base16 (TE.encodeUtf8 ident))

-- A machine's advert, as it wrote it, with the identity in it.
data Transport = Transport {identity :: Machine, advert :: Value}
  deriving (Eq, Show)

instance ToJSON Transport where
  toJSON = advert

instance FromJSON Transport where
  parseJSON value = flip (withObject "machine transport") value $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "Unsupported machine transport version"
    ident <- o .: "identity"
    unless (BL.length (encode value) <= maxBytes) $ fail "The machine transport is too long"
    pure (Transport ident value)
    where
      -- Bounds each registration in etcd.
      maxBytes = 16384

sameMachine :: Transport -> Transport -> Bool
sameMachine a b = identity a == identity b

-- The addresses that idr-connectivity gives to machines, of both families. Its
-- selection moves a WireGuard peer from the one to the other.
data Ranges = Ranges (Maybe (AddrRange IPv4)) (Maybe (AddrRange IPv6))

ranges :: IO Ranges
ranges = do
  v4 <- (>>= readMaybe) <$> lookupEnv "IDR_CONNECTIVITY_V4"
  v6 <- traverse (maybe (fail "Invalid IPv6 transport prefix") (pure . Address.network) . Address.prefix) =<< lookupEnv "IDR_CONNECTIVITY_V6"
  pure (Ranges v4 v6)

alias :: Ranges -> Machine -> Maybe IP
alias (Ranges _ v6) (Machine key) = IPv6 . (`Address.aliasIn` key) <$> v6

isStable :: Ranges -> IP -> Bool
isStable (Ranges v4 _) (IPv4 a) = any (isMatchedTo a) v4
isStable (Ranges _ v6) (IPv6 a) = any (isMatchedTo a) v6

-- The address that packets to a machine take now, and whether its path adds
-- headers of its own.
data Selected = Selected {address :: IP, enlarged :: Bool}

-- Reads idr-connectivity's selection for a machine by its stable IPv6 address.
-- idr-networkd moves installed peers when the selection changes. The file is
-- parsed once per change, for all workloads.
selectedReader :: IO (IO (IP -> Maybe Selected))
selectedReader = do
  cache <- newMVar (Nothing, Map.empty)
  pure . modifyMVar cache $ \previous@(known, selections) -> do
    result <- trySync $ do
      status <- optionalFile (getFileStatus selectionFile)
      let version = (\s -> (deviceID s, fileID s, modificationTimeHiRes s)) <$> status
      if version == known
        then pure previous
        else (version,) . maybe selections (Map.fromList . entries) <$> (readOptionalFile selectionFile >>= traverse (decodeJson selectionFile))
    -- A file that is missing or malformed says nothing about the paths. The
    -- stable IPv6 address works as well, once idr-networkd moved the peer.
    next <- either (\err -> previous <$ logLine ("Ignored the selected paths: " ++ describe err)) pure result
    pure (next, (`Map.lookup` snd next))

selectionFile :: FilePath
selectionFile = "/run/idr-connectivity/paths.json"

newtype Selection = Selection {entries :: [(IP, Selected)]}

instance FromJSON Selection where
  parseJSON = withObject "selected paths" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "Unsupported version of the selected paths"
    Selection <$> (o .: "paths" >>= traverse path)
    where
      path = withObject "selected path" $ \o -> do
        machine <- o .: "ipv6" >>= ip
        overhead <- o .: "overhead"
        chosen <- o .: "selected" >>= ip
        pure (machine, Selected chosen (overhead > (0 :: Int)))
      ip text = maybe (fail ("Invalid IP address " ++ show text)) pure (readMaybe text)

-- This machine's advert ------------------------------------------------------

-- Runs the action with each valid advert in the file. One that is missing or
-- malformed says nothing about the machine's transport, so the caller keeps
-- the last one.
follow :: FilePath -> (Transport -> IO ()) -> IO a
follow path action = withINotify $ \inotify -> forever $ do
  changed <- newTVarIO False
  let directory = B.pack (takeDirectory path)
      watch = addWatch inotify [MoveIn, CloseWrite, DeleteSelf] directory (const (atomically (writeTVar changed True)))
  -- The directory can come after this program and be replaced under it. Watch
  -- the current one before reading, and read again now and then in case an
  -- event was missed.
  bracket (trySync watch) (either (const (pure ())) (void . trySync . removeWatch)) $ \watching -> do
    outcome <- trySync (readOptionalFile path >>= traverse (decodeJson path))
    either (logLine . ("Ignored the machine transport: " ++) . describe) (mapM_ action) outcome
    case watching of
      Right _ -> void (timeout 300000000 (atomically (readTVar changed >>= check)))
      Left _ -> threadDelay 2000000

-- The last advert survives an agent restart, during which the file can be
-- missing. Without it, every peer would move its endpoint.
savedFile :: FilePath
savedFile = "/run/idr-mesh-agent/transport.json"

-- See `encodeState`.
savedVersion :: Int
savedVersion = 1

saved :: IO (Maybe Transport)
saved = readSaved savedVersion savedFile

save :: Transport -> IO ()
save = atomicWrite savedFile . encodeState savedVersion

-- The peers' adverts, for idr-connectivity -----------------------------------

-- Its group can read it, unlike the agent's private runtime directory.
exportDirectory :: FilePath
exportDirectory = "/run/idr-mesh-transport"

exportFile :: String -> FilePath
exportFile name = exportDirectory </> name <.> "json"

-- Each peer machine's advert, the WireGuard ports of its peers, whether any of
-- their registrations is in etcd, and this end's port. A peer that left etcd
-- stays, so that a path that still works is kept, but idr-connectivity need
-- not look for another.
encodeExport :: Int -> [(Transport, Int, Bool)] -> ByteString
encodeExport localPort peers =
  BL.toStrict (encode (object ["version" .= (1 :: Int), "peers" .= map entry (Map.elems machines)])) <> "\n"
  where
    machines = Map.fromListWith (flip (<>)) [(identity t, NE.singleton p) | p@(t, _, _) <- sortOn order peers]
    order (t, port, present) = (identity t, not present, port)
    entry ps@((t, _, present) :| _) =
      object ["transport" .= t, "ports" .= [port | (_, port, _) <- toList ps], "localPort" .= localPort, "present" .= present]
