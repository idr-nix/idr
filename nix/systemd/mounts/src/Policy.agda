{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

-- Changing a view can expose the directory underneath or disconnect
-- a participant's submounts. Only replace a confirmed, idle view.
replace : Bool → Bool → Bool → Bool
replace true false false = true
replace _ _ _ = false

@0 owned : ∀ identity nested groupBusy → replace identity nested groupBusy ≡ true → identity ≡ true
owned true _ _ _ = refl
owned false _ _ ()

@0 keep-child : ∀ identity groupBusy → replace identity true groupBusy ≡ false
keep-child false _ = refl
keep-child true _ = refl

@0 keep-group : ∀ identity nested → replace identity nested true ≡ false
keep-group false _ = refl
keep-group true false = refl
keep-group true true = refl
