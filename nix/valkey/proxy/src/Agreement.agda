{-# OPTIONS --safe --erasure #-}

-- Each distinct Sentinel contributes at most one answer to the poll.
-- Count missing voters against each candidate, even during a partition.
module Agreement where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; _<_)

accept : (quorum votes others : Nat) → Bool
accept q v o with v < q
... | true = false
... | false = o < v

quorum-required : ∀ q v o → accept q v o ≡ true → (v < q) ≡ false
quorum-required q v o proof with v < q
quorum-required q v o () | true
... | false = refl

majority-required : ∀ q v o → accept q v o ≡ true → (o < v) ≡ true
majority-required q v o proof with v < q
majority-required q v o () | true
... | false = proof

-- If even the voters supporting a competing candidate are outnumbered
-- by this candidate, a poll must not admit the competitor.
outnumbered : ∀ q v o → (o < v) ≡ false → accept q v o ≡ false
outnumbered q v o proof with v < q
... | true = refl
... | false = proof
