{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.List using (List; []; _∷_)
open import Policy using (Holder; Plan)
import Policy

-- own and same describe the loop devices that hold the requested image.
plan : {@0 A R : Set} → (A → Bool) → (A → Bool) → R → R → R → List A → R
plan {A} {R} own same refuse keep create loops = choose (Policy.plan (holders loops))
  where
  holder : Bool → Bool → Holder
  holder false _ = Holder.foreign
  holder true false = Holder.sibling
  holder true true = Holder.same

  holders : List A → List Holder
  holders [] = []
  holders (x ∷ xs) = holder (own x) (same x) ∷ holders xs

  choose : Plan → R
  choose Plan.refuse = refuse
  choose Plan.keep = keep
  choose Plan.create = create
{-# COMPILE GHC plan as plan #-}

clearing : {@0 A : Set} → (A → Bool) → List A → List A
clearing = Policy.clearing
{-# COMPILE GHC clearing as clearing #-}
