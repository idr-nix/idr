{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

-- Every function in a hardware group must have the same consumers.
permit : Bool → Bool → Bool → Bool
permit true true true = true
permit _ _ _ = false

@0 identified : ∀ covered same-owner → permit false covered same-owner ≡ false
identified _ _ = refl

@0 complete : ∀ identity same-owner → permit identity false same-owner ≡ false
complete false _ = refl
complete true _ = refl

@0 exclusive : ∀ identity covered → permit identity covered false ≡ false
exclusive false _ = refl
exclusive true false = refl
exclusive true true = refl
