-- The types that Policy.agda decides on.
module Decision where

data Command = Add | Check | Delete deriving (Eq, Show)

data Record = None | Pending | Attached deriving (Eq, Show)

data Namespace = Missing | Recorded | Free | Claimed deriving (Eq, Show)

data Decision = Create | Repair | Reuse | Verify | Remove | Refuse deriving (Eq, Show)
