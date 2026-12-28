-- The kernel's vocabulary for one membership of an organization.
module IDR.Vaultwarden.Types (State (..), Mark (..), Role (..), Action (..)) where

data State = Absent | Invited | Accepted | Confirmed | Revoked
  deriving (Eq, Show)

data Mark = Unmarked | Ours | Retired | Foreign
  deriving (Eq, Show)

data Role = User | Elevated | Owner
  deriving (Eq, Show)

data Action = Leave | Invite | Adopt | Maintain | Await | Confirm | Restore | Revoke | ByHand | Conflict | Protected
  deriving (Eq, Show)
