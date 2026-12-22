{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; _<_)

-- A new value displaces the last current value. Observing the same
-- value again may expire the overlap but must never start another one.
previous : {A : Set} → Bool → Nat → Nat → A → Maybe A → Maybe A
previous changed now deadline last saved with now < deadline
... | false = nothing
... | true with changed
...   | true = just last
...   | false = saved

module _ {A : Set} (now deadline : Nat) (last : A) (saved : Maybe A) where
  @0 expired : ∀ changed → (now < deadline) ≡ false →
    previous changed now deadline last saved ≡ nothing
  expired changed due rewrite due = refl

  @0 unchanged : (now < deadline) ≡ true →
    previous false now deadline last saved ≡ saved
  unchanged early rewrite early = refl

  @0 immediate-predecessor : (now < deadline) ≡ true →
    previous true now deadline last saved ≡ just last
  immediate-predecessor early rewrite early = refl
