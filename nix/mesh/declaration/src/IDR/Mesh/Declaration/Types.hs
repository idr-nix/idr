-- The Haskell side of the kernel's types; see
-- IDR/Mesh/Declaration/Kernel.agda for what each means. MAlonzo binds them by
-- constructor, in this order.
module IDR.Mesh.Declaration.Types
  ( Stored (..),
    Decision (..),
    Answer (..),
  )
where

data Stored = Absent | Damaged | Own | Other Integer

data Decision = Current | Superseded | Propose

data Answer = Follows | Another | Unknown
