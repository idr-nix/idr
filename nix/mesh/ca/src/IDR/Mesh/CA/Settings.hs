{-# LANGUAGE OverloadedStrings #-}

-- certificates.json, which a service's module writes for the root step that
-- keeps its CA and issues its certificates.
module IDR.Mesh.CA.Settings
  ( Settings (..),
    Issued (..),
    SpiffeId,
    spiffeIdText,
    files,
  )
where

import Data.Aeson
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T

data Settings = Settings
  { unit :: Text,
    -- The passphrase, caSecret.
    secret :: FilePath,
    -- The shared value as the mesh stores it for the service's instances.
    current :: FilePath,
    -- The fingerprints that every reporting instance relies on.
    relied :: FilePath,
    -- Where root proposes the value; the mesh's agent takes it from there.
    proposal :: FilePath,
    -- A directory of root's on the proposal's filesystem, to write it in first.
    drafts :: FilePath,
    -- The mesh's command.
    mesh :: FilePath,
    -- Root's state for the service's mesh and ID.
    state :: FilePath,
    issuedDirectory :: FilePath,
    -- The group that reads the issued files, besides root; none without.
    group :: Maybe Text,
    -- The names that the service's CA may sign for; any without.
    limit :: Maybe [Text],
    -- A command to run once an issued file has changed, as one that has the
    -- workload read its certificates again.
    renewed :: Maybe [String],
    issued :: [Issued]
  }

-- A SPIFFE ID as the specification writes it: spiffe://, a trust domain of
-- lowercase letters, digits, dots, dashes and underscores, and a path of
-- segments of letters, digits, dots, dashes and underscores, none of them
-- `.` or `..`. Such an ID needs no quoting among a certificate's names.
newtype SpiffeId = SpiffeId Text
  deriving (Eq)

spiffeIdText :: SpiffeId -> Text
spiffeIdText (SpiffeId text) = text

instance ToJSON SpiffeId where
  toJSON = toJSON . spiffeIdText

instance FromJSON SpiffeId where
  parseJSON = withText "SPIFFE ID" $ \raw ->
    case T.splitOn "/" <$> T.stripPrefix "spiffe://" raw of
      Just (domain : path@(_ : _))
        | T.length raw <= 2048 && named domainCharacter domain && all segment path -> pure (SpiffeId raw)
      _ -> fail "a SPIFFE ID is spiffe://<trust domain>/<path>, as the SPIFFE specification writes them"
    where
      named allowed text = not (T.null text) && T.all allowed text
      domainCharacter c = isAsciiLower c || isDigit c || c `elem` ("._-" :: String)
      segment text = named (\c -> domainCharacter c || isAsciiUpper c) text && text `notElem` [".", ".."]

-- A certificate to issue: for these names and so many days, written as one
-- file with its chain and key, as two with the chain and with the key, or
-- both. An intermediate CA has no names: it signs servers' certificates for
-- whatever names the service's CA may sign for. With an identity, the
-- certificate also tells who presents it, as its only URI name.
data Issued = Issued
  { label :: Text,
    names :: [Text],
    identity :: Maybe SpiffeId,
    intermediate :: Bool,
    days :: Integer,
    combined :: Maybe FilePath,
    certificate :: Maybe FilePath,
    key :: Maybe FilePath
  }

files :: Issued -> [FilePath]
files entry = catMaybes [combined entry, certificate entry, key entry]

instance FromJSON Settings where
  parseJSON = withObject "certificates.json" $ \o ->
    Settings
      <$> o .: "unit"
      <*> o .: "secret"
      <*> o .: "current"
      <*> o .: "relied"
      <*> o .: "proposal"
      <*> o .: "drafts"
      <*> o .: "mesh"
      <*> o .: "state"
      <*> o .: "issuedDirectory"
      <*> o .:? "group"
      <*> o .:? "limit"
      <*> o .:? "renewed"
      <*> o .: "issued"

instance FromJSON Issued where
  parseJSON = withObject "issued certificate" $ \o ->
    Issued
      <$> o .: "label"
      <*> o .: "names"
      <*> o .:? "spiffe"
      <*> o .:? "ca" .!= False
      <*> o .:? "days" .!= 7
      <*> o .:? "combined"
      <*> o .:? "certificate"
      <*> o .:? "key"
