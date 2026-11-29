{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

-- The files through which root and the mesh exchange a service's shared
-- value: root proposes a value, and reads the one stored in etcd.
module IDR.Common.MeshValue
  ( Revision,
    toRevision,
    revisionNumber,
    nextRevision,
    Proposal (..),
    Stored (..),
  )
where

import Data.Aeson
import Data.Int (Int64)

-- An actual etcd revision. Zero on the wire requests the latest state.
newtype Revision = Revision Int64
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON)

revisionNumber :: Revision -> Int64
revisionNumber (Revision n) = n

toRevision :: (MonadFail m) => Int64 -> m Revision
toRevision n
  | n > 0 = pure (Revision n)
  | otherwise = fail "An etcd revision must be positive"

instance FromJSON Revision where
  parseJSON value = parseJSON value >>= toRevision

nextRevision :: (MonadFail m) => Revision -> m Revision
nextRevision (Revision n)
  | n == maxBound = fail "No revision follows the maximum etcd revision"
  | otherwise = pure (Revision (n + 1))

-- {"replaces": <revision or null>, "value": ...}: stored if the value it
-- replaces is still current, or if there is none for null.
data Proposal = Proposal {replaces :: Maybe Revision, proposed :: Value}

instance FromJSON Proposal where
  parseJSON = withObject "shared value proposal" $ \o ->
    Proposal <$> o .: "replaces" <*> o .: "value"

instance ToJSON Proposal where
  toJSON p = object ["replaces" .= replaces p, "value" .= proposed p]

-- {"revision": ..., "value": ...}: a value as etcd stores it.
data Stored = Stored {revision :: Revision, value :: Value}

instance FromJSON Stored where
  parseJSON = withObject "stored shared value" $ \o ->
    Stored <$> o .: "revision" <*> o .: "value"

instance ToJSON Stored where
  toJSON s = object ["revision" .= revision s, "value" .= value s]
