{-# OPTIONS --erasure #-}

module Fallback where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List
open import Agda.Builtin.Maybe
open import Agda.Builtin.Nat using (Nat; _+_; _<_)

-- Keep the start of a continuous outage on the monotonic clock. Missing
-- reports and sources in disagreement both break the interval.
since : Nat → Maybe Nat → List (Maybe Bool) → Maybe Nat
since now prior (just true ∷ rest) = since now prior rest
since now prior (just false ∷ _) = nothing
since now prior (nothing ∷ _) = nothing
since now nothing [] = just now
since now (just start) [] = just start
{-# COMPILE GHC since as since #-}

allow : Nat → Nat → Maybe Nat → Bool
allow now delay nothing = false
allow now delay (just start) with now < (start + delay)
... | true = false
... | false = true
{-# COMPILE GHC allow as allow #-}

data Outage (now delay : Nat) : Maybe Nat → List (Maybe Bool) → Set where
  first : (now < (now + delay)) ≡ false → Outage now delay nothing []
  continued : ∀ {start} → (now < (start + delay)) ≡ false → Outage now delay (just start) []
  down : ∀ {prior rest} → Outage now delay prior rest → Outage now delay prior (just true ∷ rest)

private
  impossible : ∀ {A : Set} → false ≡ true → A
  impossible ()

sound : ∀ now delay prior observations →
  allow now delay (since now prior observations) ≡ true → Outage now delay prior observations
sound now delay nothing [] ok with now < (now + delay) in elapsed
... | false = first elapsed
... | true = impossible ok
sound now delay (just start) [] ok with now < (start + delay) in elapsed
... | false = continued elapsed
... | true = impossible ok
sound now delay prior (nothing ∷ _) ()
sound now delay prior (just false ∷ _) ()
sound now delay prior (just true ∷ rest) ok = down (sound now delay prior rest ok)
