-- The Haskell side of the kernel's types; see IDR/Envoy/CA/Kernel.agda for
-- what each means. MAlonzo binds them by constructor, in this order.
module IDR.Envoy.CA.Types
  ( Stored (..),
    Holding (..),
    Facts (..),
    Action (..),
  )
where

data Stored
  = Missing
  | Corrupt
  | -- The generation and the lineage: each CA's signer but the oldest's,
    -- counted from the CA after it.
    Present Integer [Integer]

data Holding = NotHeld | HeldSame | HeldOther
  deriving (Eq)

data Facts = Facts
  { stored :: Stored,
    adopted :: Maybe Integer,
    opensCurrent :: Bool,
    holdings :: [Holding],
    expiring :: Bool,
    relied :: Bool
  }

data Action
  = ProposeAdopted
  | Bootstrap
  | Repair
  | Maintain Bool Bool
  | Rotate Integer
  | Wait Integer
  | Unlisted
