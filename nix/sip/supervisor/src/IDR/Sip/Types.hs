-- The Haskell twins of the kernel's types; see Foreign.agda.
module IDR.Sip.Types
  ( Slotting (..),
  )
where

data Slotting = Start | StopOldest | Hold | Idle
