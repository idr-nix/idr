{-# OPTIONS --safe --erasure #-}

module AccessPolicy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; zero; suc; _<_; _==_)

private
  raise : Nat → Nat → Nat
  raise a b with a < b
  ... | true = b
  ... | false = a

  @0 irrefl : ∀ n → (n < n) ≡ false
  irrefl zero = refl
  irrefl (suc n) = irrefl n

  @0 reverse : ∀ a b → (a < b) ≡ true → (b < a) ≡ false
  reverse zero (suc _) _ = refl
  reverse (suc a) (suc b) proof = reverse a b proof

  @0 preserves : ∀ a b → (raise a b < a) ≡ false
  preserves a b with a < b in result
  ... | true = reverse a b result
  ... | false = irrefl a

  @0 enforces : ∀ a b → (raise a b < b) ≡ false
  enforces a b with a < b in result
  ... | true = irrefl b
  ... | false = result

  @0 trans : ∀ a b c → (a < b) ≡ false → (b < c) ≡ false → (a < c) ≡ false
  trans _ _ zero _ _ = refl
  trans (suc a) (suc b) (suc c) ab bc = trans a b c ab bc

-- Zero stands for no previous grant. The minimum is persistent even
-- when a later deployment no longer requires strict forward progress.
floorFor : Bool → Nat → Nat → Nat → Nat
floorFor true saved minimum _ = raise saved minimum
floorFor false saved minimum previous = raise (raise saved minimum) previous

@0 monotone : ∀ allow saved minimum previous →
  (floorFor allow saved minimum previous < saved) ≡ false
monotone true s m _ = preserves s m
monotone false s m p = trans (raise (raise s m) p) (raise s m) s (preserves (raise s m) p) (preserves s m)

@0 configured : ∀ allow saved minimum previous →
  (floorFor allow saved minimum previous < minimum) ≡ false
configured true s m _ = enforces s m
configured false s m p = trans (raise (raise s m) p) (raise s m) m (preserves (raise s m) p) (enforces s m)

@0 strict : ∀ saved minimum previous →
  (floorFor false saved minimum previous < previous) ≡ false
strict s m p = enforces (raise s m) p

-- A different key can sign the same grant on rotation. A second grant
-- with different rights must have a different generation.
accept : Nat → Nat → Nat → Bool → Bool
accept floor previous candidate same with candidate < floor
... | true = false
... | false with previous == candidate
...   | true = same
...   | false = true

@0 below : ∀ floor previous candidate same → (candidate < floor) ≡ true →
  accept floor previous candidate same ≡ false
below f p c same proof rewrite proof = refl

@0 unique : ∀ floor previous candidate → (previous == candidate) ≡ true →
  accept floor previous candidate false ≡ false
unique f p c proof with c < f
... | true = refl
... | false rewrite proof = refl
