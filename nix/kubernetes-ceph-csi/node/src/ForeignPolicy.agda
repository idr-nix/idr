{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat)
import Policy
open Policy using (segment)

-- inside, host and count of a segment, then start and length of a range.
locate : Nat → Nat → Nat → Nat → Nat → Maybe Nat
locate inside host count start length with Policy.locate (segment inside host count) start length
... | just found = just (Policy.hostStart found)
... | nothing = nothing
{-# COMPILE GHC locate as locate #-}

-- Nothing while kubelet has yet to assign a slot, otherwise the decision.
admit : Bool → Bool → Bool → Maybe Bool
admit known exposed vacant with Policy.admit (if known) exposed vacant
  where
    if : Bool → Policy.Assignment
    if true = Policy.assigned
    if false = Policy.unassigned
... | Policy.wait = nothing
... | Policy.map = just true
... | Policy.refuse = just false
{-# COMPILE GHC admit as admit #-}

withdraw : Bool → Bool → Bool → Bool
withdraw = Policy.withdraw
{-# COMPILE GHC withdraw as withdraw #-}

unstage : Bool → Bool
unstage = Policy.unstage
{-# COMPILE GHC unstage as unstage #-}
