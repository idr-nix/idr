{-# LANGUAGE OverloadedStrings #-}

-- Application health has its own keys, so a transition never changes the
-- registration revision used to choose peers.
module IDR.Mesh.Readiness
  ( Readiness (..),
    ready,
    unknown,
    draining,
    eligible,
    healthKey,
    restartKey,
    reservationKey,
    Report (..),
    withdraw,
    Drain (..),
    parseDrain,
  )
where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import IDR.Mesh.Identity
import IDR.Mesh.PublicKey (PublicKey)

data Readiness = Readiness {state :: Text, checks :: Map Text Text} deriving (Eq, Show)

ready, unknown, draining :: Readiness
ready = Readiness "ready" Map.empty
unknown = Readiness "unknown" Map.empty
draining = Readiness "draining" Map.empty

eligible :: Readiness -> Bool
eligible h = state h == "ready"

instance FromJSON Readiness where
  parseJSON = withObject "readiness" parseReadiness

parseReadiness :: Object -> Parser Readiness
parseReadiness o = do
  s <- o .: "state"
  cs <- o .: "checks"
  unless (s `elem` ["ready", "draining", "unready", "unknown"]) $ fail "Invalid mesh readiness state"
  unless (all (`elem` ["pass", "fail", "unknown"]) cs) $ fail "Invalid mesh health check result"
  pure (Readiness s cs)

instance ToJSON Readiness where
  toJSON h = object ["state" .= state h, "checks" .= checks h]

healthKey :: MeshPrefix -> ServiceId -> InstanceId -> Text
healthKey prefix service ident = servicePrefix prefix service <> "health/" <> instanceIdText ident

restartKey :: MeshPrefix -> ServiceId -> Text
restartKey prefix service = servicePrefix prefix service <> "turns/restart"

-- The service-wide key is exclusive. Concurrent restarts each use their
-- own registration's lease, so losing one never releases another.
reservationKey :: MeshPrefix -> ServiceId -> InstanceId -> Text
reservationKey prefix service ident = restartKey prefix service <> "/" <> instanceIdText ident

data Report = Report {owner :: PublicKey, invocation :: Maybe Text, readiness :: Readiness} deriving (Eq, Show)

-- Older peer agents only know the exclusive turn. Publish a concurrent
-- withdrawal in the health record they already read. Only a passing
-- report can become draining, so cancellation can restore it exactly.
withdraw :: Text -> Report -> Report
withdraw old h
  | invocation h == Just old && eligible (readiness h) = h {readiness = (readiness h) {state = "draining"}}
  | otherwise = h

parseReport :: Object -> Parser Report
parseReport o = do
  key <- o .: "publicKey"
  inv <- o .: "invocation"
  unless (maybe True (lowerHex 32) inv) $ fail "Invalid systemd invocation ID"
  h <- parseReadiness o
  unless (not (eligible h) || inv /= Nothing) $ fail "A ready report needs its systemd invocation ID"
  pure (Report key inv h)

instance FromJSON Report where
  parseJSON = withObject "mesh health report" $ \o -> version1 o >> parseReport o

instance ToJSON Report where
  toJSON (Report key inv h) = object ["version" .= (1 :: Int), "publicKey" .= key, "invocation" .= inv, "state" .= state h, "checks" .= checks h]

version1 :: Object -> Parser ()
version1 o = do
  v <- o .: "version" :: Parser Int
  unless (v == 1) $ fail "Unsupported mesh readiness record"

-- A maintenance turn that is withdrawing a unit. Other turn modes
-- coordinate work that does not withdraw the instance.
data Drain = Drain {instanceId :: InstanceId, publicKey :: PublicKey, oldInvocation :: Text} deriving (Eq, Show)

parseDrain :: Value -> Parser Drain
parseDrain = withObject "mesh restart turn" $ \o -> do
  version1 o
  mode <- o .: "mode"
  phase <- o .: "phase"
  unless (mode == ("restart" :: Text) && phase == ("draining" :: Text)) $ fail "Not a draining restart"
  inv <- o .: "invocation"
  unless (lowerHex 32 inv) $ fail "Invalid draining invocation"
  Drain <$> o .: "instance" <*> o .: "publicKey" <*> pure inv
