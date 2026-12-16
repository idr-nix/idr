{-# OPTIONS --erasure #-}
module Version where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List
open import Agda.Builtin.Nat

-- The bounds include the last successful start, the highest attempted
-- version and every other API server that could still be serving.
near : Nat → Nat → Bool
near zero zero = true
near zero (suc zero) = true
near zero (suc (suc _)) = false
near (suc n) (suc m) = near n m
near (suc zero) zero = true
near (suc (suc _)) zero = false

admit : Nat → List Nat → Bool
admit n [] = true
admit n (m ∷ ms) with near n m
... | false = false
... | true = admit n ms
{-# COMPILE GHC admit as admit #-}

private
  data Adjacent (n : Nat) : Nat → Set where
    same : Adjacent n n
    above : Adjacent n (suc n)
    below : ∀ {m} → n ≡ suc m → Adjacent n m

  @0 step : ∀ {n m} → Adjacent n m → Adjacent (suc n) (suc m)
  step same = same
  step above = above
  step (below refl) = below refl

  @0 sound : ∀ n m → near n m ≡ true → Adjacent n m
  sound zero zero _ = same
  sound zero (suc zero) _ = above
  sound (suc zero) zero _ = below refl
  sound (suc n) (suc m) p = step (sound n m p)

  data Member (n : Nat) : List Nat → Set where
    here : ∀ {ns} → Member n (n ∷ ns)
    there : ∀ {m ns} → Member n ns → Member n (m ∷ ns)

  -- An admission cannot skip a minor or put any two servers more than
  -- one apart, irrespective of which server wins the etcd transaction.
  @0 safe : ∀ n ms {m} → admit n ms ≡ true → Member m ms → Adjacent n m
  safe n (m ∷ ms) p member with near n m in eq
  ... | false = impossible p
    where
    impossible : ∀ {A : Set} → false ≡ true → A
    impossible ()
  ... | true with member
  ...   | here = sound n m eq
  ...   | there tail = safe n ms p tail

-- A step needs the assent of every server, including those still running
-- the previous binary. Readiness and the restart turn are checked separately.
advance : Nat → List Nat → Nat
advance n [] = suc n
advance n (m ∷ ms) with n < m
... | true = advance n ms
... | false = n
{-# COMPILE GHC advance as advance #-}

private
  @0 one-step : ∀ n ms → Adjacent n (advance n ms)
  one-step n [] = above
  one-step n (m ∷ ms) with n < m
  ... | true = one-step n ms
  ... | false = same

  @0 supported : ∀ n ms {m} → advance n ms ≡ suc n → Member m ms → (n < m) ≡ true
  supported n (m ∷ ms) p member with n < m in eq
  ... | true with member
  ...   | here = eq
  ...   | there tail = supported n ms p tail
  supported n (m ∷ ms) p member | false = impossible n p
    where
    impossible : ∀ {A : Set} k → k ≡ suc k → A
    impossible (suc k) e = impossible k (inject _ _ e)
      where
      inject : ∀ a b → suc a ≡ suc b → a ≡ b
      inject _ _ refl = refl
