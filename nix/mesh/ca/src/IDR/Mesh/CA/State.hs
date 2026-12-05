{-# LANGUAGE OverloadedStrings #-}

-- Root's state for a service's mesh and ID, in a private directory:
--
-- \* cas/<fingerprint>.json, each CA that the instance holds, with its key:
--   the one it adopted and those it proposed, while the value may list them;
-- \* adopted.json, the value it last adopted, to propose again when etcd loses
--   it or goes back to an older one;
-- \* leaves/<name>.json, each issued certificate and its key;
-- \* issuing, the fingerprint of the CA it issues with, for the mesh.
--
-- Each file is {"version": 1, "state": ...}, and its format only grows.
module IDR.Mesh.CA.State
  ( Held (..),
    readHolding,
    hold,
    forget,
    readAdopted,
    adopt,
    Leaf (..),
    readLeaf,
    keepLeaf,
    leavesDirectory,
    casDirectory,
  )
where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Certificate (Certificate, fingerprint, fingerprintText, parsePem, pem)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, removeIfExists, write)
import IDR.Common.Log (logLine)
import IDR.Common.State qualified as State
import IDR.Mesh.CA.Settings (SpiffeId)
import System.FilePath (takeExtension, (</>))

version :: Int
version = 1

-- A CA that the instance holds: its key in its own state.
data Held = Held
  { heldCa :: Certificate,
    heldKey :: Text,
    -- The SHA-256 of the passphrase that opened or sealed it.
    heldUnder :: Text,
    -- The generation of the value that listed it when the instance adopted
    -- it, or that its proposal was for.
    heldFor :: Integer,
    -- The names that it may sign for; any without.
    heldLimit :: Maybe [Text]
  }

instance ToJSON Held where
  toJSON h = object ["certificate" .= pem (heldCa h), "key" .= heldKey h, "passphrase" .= heldUnder h, "generation" .= heldFor h, "names" .= heldLimit h]

parseHeld :: Value -> Parser Held
parseHeld = withObject "held CA" $ \o ->
  Held
    <$> (o .: "certificate" >>= either fail pure . parsePem)
    <*> o .: "key"
    <*> o .: "passphrase"
    <*> o .: "generation"
    <*> o .:? "names"

casDirectory :: FilePath -> FilePath
casDirectory state = state </> "cas"

-- A file that is not one is left out; the instance can do without it.
readHolding :: FilePath -> IO [Held]
readHolding state = do
  files <- filter ((== ".json") . takeExtension) <$> listIfPresent (casDirectory state)
  catMaybes <$> traverse one files
  where
    one name = do
      let path = casDirectory state </> name
      held <- State.readHeld version parseHeld path
      case held of
        State.Held h -> pure (Just h)
        State.Absent -> pure Nothing
        State.Unusable reason -> Nothing <$ logLine (path ++ ": not a CA that the instance holds: " ++ reason)

heldPath :: FilePath -> Certificate -> FilePath
heldPath state ca = casDirectory state </> T.unpack (fingerprintText (fingerprint ca)) ++ ".json"

hold :: FilePath -> Held -> IO ()
hold state h = privateFile (heldPath state (heldCa h)) >>= \f -> write Atomic (Just 0o600) f (State.encodeState version h)

forget :: FilePath -> Certificate -> IO ()
forget state = removeIfExists . heldPath state

adoptedPath :: FilePath -> FilePath
adoptedPath state = state </> "adopted.json"

-- The value as it was shared, so that a value proposed again is that one.
readAdopted :: FilePath -> IO (Maybe Value)
readAdopted state = do
  held <- State.readHeld version parseJSON (adoptedPath state)
  case held of
    State.Held value -> pure (Just value)
    State.Absent -> pure Nothing
    State.Unusable reason -> Nothing <$ logLine (adoptedPath state ++ ": no adopted value: " ++ reason)

adopt :: FilePath -> Value -> IO ()
adopt state value = privateFile (adoptedPath state) >>= \f -> write Atomic (Just 0o600) f (State.encodeState version value)

-- With the names, the identity and the days that it was issued for.
data Leaf = Leaf {leafCertificate :: Certificate, leafKey :: Text, leafNames :: [Text], leafIdentity :: Maybe SpiffeId, leafDays :: Integer}

instance ToJSON Leaf where
  toJSON l = object ["certificate" .= pem (leafCertificate l), "key" .= leafKey l, "names" .= leafNames l, "identity" .= leafIdentity l, "days" .= leafDays l]

parseLeaf :: Value -> Parser Leaf
parseLeaf = withObject "leaf" $ \o -> Leaf <$> (o .: "certificate" >>= either fail pure . parsePem) <*> o .: "key" <*> o .:? "names" .!= [] <*> o .:? "identity" <*> o .:? "days" .!= 0

leavesDirectory :: FilePath -> FilePath
leavesDirectory state = state </> "leaves"

-- A leaf that cannot be read is issued again.
readLeaf :: FilePath -> IO (Maybe Leaf)
readLeaf path = State.readStateWith version parseLeaf path

keepLeaf :: FilePath -> Leaf -> IO ()
keepLeaf path l = privateFile path >>= \f -> write Atomic (Just 0o600) f (State.encodeState version l)
