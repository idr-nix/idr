-- The Haskell twins of the kernel's types; see Foreign.agda.
module IDR.Coturn.Types
  ( Slotting (..),
    Actions (..),
  )
where

data Slotting = Start | StopOldest | Hold | Idle

-- Whether a new generation starts, the running ones read their files again,
-- and the user database is applied.
data Actions = Actions {newGeneration :: Bool, signal :: Bool, applyDatabase :: Bool}
