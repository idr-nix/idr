{-# LANGUAGE OverloadedStrings #-}

-- certificates.json, which the Envoy service module writes for a service with
-- idr.envoy.caSecret.
module IDR.Envoy.CA.Settings
  ( Settings (..),
    Issued (..),
  )
where

import Data.Aeson
import Data.Text (Text)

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
    -- The mesh's command.
    mesh :: FilePath,
    -- Root's state for the service's mesh and ID.
    state :: FilePath,
    issuedDirectory :: FilePath,
    issued :: [Issued]
  }

-- A domain's certificate, its chain and its key, for Envoy.
data Issued = Issued {domain :: Text, file :: FilePath}

instance FromJSON Settings where
  parseJSON = withObject "certificates.json" $ \o ->
    Settings
      <$> o .: "unit"
      <*> o .: "secret"
      <*> o .: "current"
      <*> o .: "relied"
      <*> o .: "proposal"
      <*> o .: "mesh"
      <*> o .: "state"
      <*> o .: "issuedDirectory"
      <*> o .: "issued"

instance FromJSON Issued where
  parseJSON = withObject "issued certificate" $ \o -> Issued <$> o .: "domain" <*> o .: "file"
