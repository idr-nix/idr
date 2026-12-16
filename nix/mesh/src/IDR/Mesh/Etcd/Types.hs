{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}

module IDR.Mesh.Etcd.Types
  ( ClusterId (..),
    Revision,
    toRevision,
    revisionNumber,
    nextRevision,
    LeaseId,
    leaseFromWire,
    leaseNumber,
  )
where

import Data.Aeson (FromJSON, ToJSON)
import Data.Int (Int64)
import Data.Word (Word64)
import IDR.Common.MeshValue (Revision, nextRevision, revisionNumber, toRevision)

newtype ClusterId = ClusterId Word64
  deriving stock (Eq, Ord)
  deriving newtype (Show, FromJSON, ToJSON)

-- | Lease IDs are signed and nonzero. The protobuf zero denotes a
-- persistent key and is represented by Nothing at call sites.
newtype LeaseId = LeaseId Int64
  deriving stock (Eq, Ord, Show)

leaseNumber :: LeaseId -> Int64
leaseNumber (LeaseId n) = n

leaseFromWire :: Int64 -> Maybe LeaseId
leaseFromWire 0 = Nothing
leaseFromWire n = Just (LeaseId n)
