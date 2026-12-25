-- The Haskell twins of the Agda kernel's types, which IDR.RustFS.Foreign
-- binds its own to.
module IDR.RustFS.Kernel.Types
  ( Stage (..),
    Step (..),
  )
where

data Stage = Joining | Committing deriving (Eq, Show)

data Step = Enter | Check | Apply | Abort | Commit | Finish | Wait deriving (Eq, Show)
