{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)

data ⊥ : Set where

data _∈_ {A : Set} (x : A) : List A → Set where
  here : ∀ {xs} → x ∈ (x ∷ xs)
  there : ∀ {y xs} → x ∈ xs → x ∈ (y ∷ xs)

-- A loop device that already holds the requested image.
data Holder : Set where
  foreign : Holder -- another worker's, or not made by this program
  sibling : Holder -- this worker's, for another Pod
  same : Holder -- this worker's, for this Pod

data Plan : Set where
  refuse keep create : Plan

with-own : Plan → Plan
with-own refuse = refuse
with-own _ = keep

plan : List Holder → Plan
plan [] = create
plan (foreign ∷ _) = refuse
plan (sibling ∷ hs) = plan hs
plan (same ∷ hs) = with-own (plan hs)

@0 no-sharing-with-others : ∀ {hs} → foreign ∈ hs → plan hs ≡ refuse
no-sharing-with-others here = refl
no-sharing-with-others {foreign ∷ _} (there _) = refl
no-sharing-with-others {sibling ∷ _} (there p) = no-sharing-with-others p
no-sharing-with-others {same ∷ hs} (there p) rewrite no-sharing-with-others p = refl

with-own-never-creates : ∀ p → with-own p ≡ create → ⊥
with-own-never-creates refuse ()
with-own-never-creates keep ()
with-own-never-creates create ()

@0 at-most-one-per-pod : ∀ {hs} → same ∈ hs → plan hs ≡ create → ⊥
at-most-one-per-pod {_ ∷ hs} here eq = with-own-never-creates (plan hs) eq
at-most-one-per-pod {foreign ∷ _} (there _) ()
at-most-one-per-pod {sibling ∷ _} (there p) eq = at-most-one-per-pod p eq
at-most-one-per-pod {same ∷ hs} (there _) eq = with-own-never-creates (plan hs) eq

-- Reporting an existing device to kubelet requires one for this very Pod.
@0 kept : ∀ hs → plan hs ≡ keep → same ∈ hs
kept (sibling ∷ hs) eq = there (kept hs eq)
kept (same ∷ _) _ = here

-- The loop devices a request may clear.
clearing : {@0 A : Set} → (A → Bool) → List A → List A
clearing own [] = []
clearing own (x ∷ xs) with own x
... | true = x ∷ clearing own xs
... | false = clearing own xs

@0 clears-only-own : ∀ {A : Set} (own : A → Bool) {x} xs → x ∈ clearing own xs → own x ≡ true
clears-only-own own (y ∷ ys) p with own y in eq
clears-only-own own (y ∷ ys) here | true = eq
clears-only-own own (y ∷ ys) (there p) | true = clears-only-own own ys p
clears-only-own own (y ∷ ys) p | false = clears-only-own own ys p

@0 clears-every-own : ∀ {A : Set} (own : A → Bool) {x} xs → x ∈ xs → own x ≡ true → x ∈ clearing own xs
clears-every-own own (x ∷ _) here eq with own x
clears-every-own own (x ∷ _) here refl | true = here
clears-every-own own (y ∷ ys) (there p) eq with own y
... | true = there (clears-every-own own ys p eq)
... | false = clears-every-own own ys p eq
