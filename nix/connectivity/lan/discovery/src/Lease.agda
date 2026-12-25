{-# OPTIONS --erasure #-}

-- How long a verified address stays published. Times are milliseconds on one
-- clock that never goes back.
module Lease where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _<_)

-- A valid signature that answers a challenge sent at this time.
confirm : Nat → Nat → Nat
confirm lease sent = sent + lease
{-# COMPILE GHC confirm as confirm #-}

-- The uplink changed: the address has to prove itself again within the grace
-- period. A deadline only ever comes closer.
hurry : Nat → Nat → Nat → Nat
hurry now grace until with (now + grace) < until
... | true = now + grace
... | false = until
{-# COMPILE GHC hurry as hurry #-}

current : {A : Set} → Nat → (A → Nat) → List A → List A
current now until [] = []
current now until (x ∷ rest) with now < until x
... | true = x ∷ current now until rest
... | false = current now until rest
{-# COMPILE GHC current as current #-}

-- Every way in which the program can come to a deadline.
data Deadline (lease sent : Nat) : Nat → Set where
  confirmed : Deadline lease sent (confirm lease sent)
  hurried : ∀ {until} now grace → Deadline lease sent until → Deadline lease sent (hurry now grace until)

data _∈_ {A : Set} (x : A) : List A → Set where
  here : ∀ {rest} → x ∈ (x ∷ rest)
  there : ∀ {y rest} → x ∈ rest → x ∈ (y ∷ rest)

data Unexpired {A : Set} (now : Nat) (until : A → Nat) (x : A) (entries : List A) : Set where
  unexpired : x ∈ entries → (now < until x) ≡ true → Unexpired now until x entries

private
  <-trans : ∀ a b c → (a < b) ≡ true → (b < c) ≡ true → (a < c) ≡ true
  <-trans _ zero _ ()
  <-trans _ (suc _) zero _ ()
  <-trans zero (suc _) (suc _) _ _ = refl
  <-trans (suc a) (suc b) (suc c) p q = <-trans a b c p q

  later : ∀ {A : Set} {now until} {x y : A} {entries} → Unexpired now until x entries → Unexpired now until x (y ∷ entries)
  later (unexpired member live) = unexpired (there member) live

  closer : ∀ t now grace until → (t < hurry now grace until) ≡ true → (t < until) ≡ true
  closer t now grace until live with (now + grace) < until in earlier
  ... | true = <-trans t (now + grace) until live earlier
  ... | false = live

-- Only an entry before its deadline is published.
sound : ∀ {A : Set} now (until : A → Nat) entries {x} → x ∈ current now until entries → Unexpired now until x entries
sound now until (y ∷ rest) member with now < until y in live
sound now until (y ∷ rest) here | true = unexpired here live
sound now until (y ∷ rest) (there member) | true = later (sound now until rest member)
sound now until (y ∷ rest) member | false = later (sound now until rest member)

-- Whatever happened since, a deadline that has not passed means that the
-- address answered a challenge sent within the lease.
bounded : ∀ lease sent {until} now → Deadline lease sent until → (now < until) ≡ true → (now < (sent + lease)) ≡ true
bounded lease sent now confirmed live = live
bounded lease sent now (hurried {until} at grace earlier) live = bounded lease sent now earlier (closer now at grace until live)
