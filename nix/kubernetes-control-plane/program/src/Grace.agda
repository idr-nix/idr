{-# OPTIONS --erasure #-}

-- How long an API server still trusts an authority that the cluster no
-- longer declares. Whoever has its key can act as any user until then.
module Grace where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.Maybe
open import Agda.Builtin.Nat

least : Nat → Nat → Nat
least zero _ = zero
least (suc _) zero = zero
least (suc n) (suc m) = suc (least n m)

-- With the time now, the grace time that the cluster declares, and the
-- deadline that the authority has already, if any.
deadline : Nat → Nat → Maybe Nat → Nat
deadline now grace nothing = now + grace
deadline now grace (just before) = least before (now + grace)
{-# COMPILE GHC deadline as deadline #-}

trusted : Nat → Nat → Bool
trusted now until = now < until
{-# COMPILE GHC trusted as trusted #-}

private
  data _≤_ : Nat → Nat → Set where
    z≤n : ∀ {n} → zero ≤ n
    s≤s : ∀ {n m} → n ≤ m → suc n ≤ suc m

  @0 reflexive : ∀ n → n ≤ n
  reflexive zero = z≤n
  reflexive (suc n) = s≤s (reflexive n)

  @0 least-left : ∀ n m → least n m ≤ n
  least-left zero _ = z≤n
  least-left (suc _) zero = z≤n
  least-left (suc n) (suc m) = s≤s (least-left n m)

  @0 least-right : ∀ n m → least n m ≤ m
  least-right zero _ = z≤n
  least-right (suc _) zero = z≤n
  least-right (suc n) (suc m) = s≤s (least-right n m)

  @0 not-before : ∀ {n m} → n ≤ m → (m < n) ≡ false
  not-before z≤n = refl
  not-before (s≤s p) = not-before p

  @0 plus-zero : ∀ n → (n + zero) ≡ n
  plus-zero zero = refl
  plus-zero (suc n) rewrite plus-zero n = refl

  -- Nothing extends a deadline: neither another look nor a longer grace time.
  @0 never-extended : ∀ now grace before → deadline now grace (just before) ≤ before
  never-extended now grace before = least-left before (now + grace)

  -- The declared grace time bounds the trust from the first look on.
  @0 bounded : ∀ now grace before → deadline now grace before ≤ (now + grace)
  bounded now grace nothing = reflexive (now + grace)
  bounded now grace (just before) = least-right before (now + grace)

  -- Without a grace time the trust ends at once, also for an authority that
  -- had one until now.
  @0 at-once : ∀ now before → trusted now (deadline now zero before) ≡ false
  at-once now before with bounded now zero before
  ... | p rewrite plus-zero now = not-before p
