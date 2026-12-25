{-# OPTIONS --erasure #-}

-- The kernel's functions under stable Haskell names, on Haskell's own twins
-- of its types, in IDR.Connectivity.Turn.Types.
module IDR.Connectivity.Turn.Foreign where

open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat)
import IDR.Connectivity.Turn.Kernel as K

{-# FOREIGN GHC import qualified IDR.Connectivity.Turn.Types as T #-}

data Binding : Set where
  binding : Nat → Nat → Nat → Binding
{-# COMPILE GHC Binding = data T.Held (T.Held) #-}

data Assigned : Set where
  assigned : Nat → List Binding → Assigned
{-# COMPILE GHC Assigned = data T.Assigned (T.Assigned) #-}

private
  tableIn : List Binding → K.Table
  tableIn [] = []
  tableIn (binding n p u ∷ t) = K.binding n p u ∷ tableIn t

  tableOut : K.Table → List Binding
  tableOut [] = []
  tableOut (b ∷ t) = binding (K.number b) (K.peer b) (K.until b) ∷ tableOut t

  assignedOut : Maybe K.Assigned → Maybe Assigned
  assignedOut nothing = nothing
  assignedOut (just a) = just (assigned (K.chosen a) (tableOut (K.table a)))

assign : Nat → Nat → Nat → List Nat → List Binding → Maybe Assigned
assign now until peer candidates t = assignedOut (K.assign now until peer candidates (tableIn t))
{-# COMPILE GHC assign as assign #-}
