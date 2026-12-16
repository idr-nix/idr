{-# LANGUAGE DeriveAnyClass #-}

module Settings where

import Data.Aeson (FromJSON)
import Data.Text (Text)
import GHC.Generics (Generic)
import IDR.Kubernetes.Client (Endpoint)

-- What this machine's deployment declares.
data Declared = Declared {id :: Text, templates, bindings :: [Text]}
  deriving (Generic, FromJSON)

data Settings = Settings
  { api :: Endpoint,
    readyFile, metricsFile :: FilePath,
    declaration :: Declared,
    -- | Seconds that a deployment waits.
    timeout :: Int
  }
  deriving (Generic, FromJSON)
