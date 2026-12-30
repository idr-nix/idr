{-# OPTIONS --erasure #-}

module Admission where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.Nat using (Nat; zero; suc; _<_)

-- A queued submission already occupies a slot, even before Forgejo
-- observes the first claim of the attempt.
admit : (waiting pending : Bool) (occupied capacity : Nat) → Bool
admit true false occupied capacity = occupied < capacity
admit _ _ _ _ = false
{-# COMPILE GHC admit as admit #-}

data _≤_ : Nat → Nat → Set where
  z≤n : ∀ {n} → zero ≤ n
  step : ∀ {n m} → n ≤ m → suc n ≤ suc m

private
  room : ∀ n m → (n < m) ≡ true → suc n ≤ m
  room zero (suc m) _ = step z≤n
  room (suc n) (suc m) p = step (room n m p)

data Allowed : Bool → Bool → Nat → Nat → Set where
  fresh : ∀ {n m} → suc n ≤ m → Allowed true false n m

sound : ∀ w p n m → admit w p n m ≡ true → Allowed w p n m
sound true false n m ok = fresh (room n m ok)
sound false _ _ _ ()
sound true true _ _ ()
