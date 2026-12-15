{-# OPTIONS --erasure #-}

module Access where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.Nat using (Nat; zero; suc; _==_)

-- Equality of a name alone never authorizes removal. For accounts the
-- recorded identity also has to match the source and immutable subject.
withdraw : (current managed wanted safe : Bool) → (recorded observed : Nat) → Bool
withdraw true true false true recorded observed = recorded == observed
withdraw _ _ _ _ _ _ = false
{-# COMPILE GHC withdraw as withdraw #-}

private
  equal : ∀ a b → (a == b) ≡ true → a ≡ b
  equal zero zero refl = refl
  equal zero (suc _) ()
  equal (suc _) zero ()
  equal (suc a) (suc b) p with equal a b p
  ... | refl = refl

data Authorized : Bool → Bool → Bool → Bool → Nat → Nat → Set where
  absent : ∀ id → Authorized true true false true id id

sound : ∀ c m w s a b → withdraw c m w s a b ≡ true → Authorized c m w s a b
sound true true false true a b p with equal a b p
... | refl = absent a
sound true true false false _ _ ()
sound true true true _ _ _ ()
sound true false _ _ _ _ ()
sound false _ _ _ _ _ ()
