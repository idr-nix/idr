-- The Haskell twins of the Agda kernels' types, which IDR.Valkey.Foreign
-- binds its own to.
module IDR.Valkey.Kernel.Types
  ( Answer (..),
    Found (..),
    State (..),
    Seed (..),
    Role (..),
    Range (..),
    Step (..),
  )
where

data Answer = NoAnswer | Another | Me Bool deriving (Eq, Show)

data Found = Empty | Present deriving (Eq, Show)

data State = Fresh | Kept deriving (Eq, Show)

data Seed = Keep | Follow | Self | WaitForPeers deriving (Eq, Show)

data Role = Primary | Replica | WaitForFailover deriving (Eq, Show)

-- The first and the last slot.
data Range = Range Integer Integer deriving (Eq, Show)

data Step = FollowOwner | FollowLeader | Claim | Stay | Wait deriving (Eq, Show)
