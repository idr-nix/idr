{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _-_; _==_)

@0 same : ∀ m n → (m == n) ≡ true → m ≡ n
same zero zero _ = refl
same (suc m) (suc n) p with same m n p
... | refl = refl

-- IDs of the worker that begin at inside, and the host's that back them.
record Segment : Set where
  constructor segment
  field
    inside host count : Nat

open Segment

-- The whole range lies in the segment: offset IDs precede it, rest follow.
record Within (s : Segment) (start length : Nat) : Set where
  constructor within
  field
    offset rest : Nat
    @0 begins : inside s + offset ≡ start
    @0 ends : (offset + length) + rest ≡ count s

locate : ∀ s start length → Maybe (Within s start length)
locate s start length = decide (start - inside s)
  where
    ending : ∀ offset → @0 (inside s + offset ≡ start) → Maybe (Within s start length)
    ending offset begins = check ((offset + length + rest) == count s) refl
      where
        rest = count s - (offset + length)
        check : ∀ b → @0 (((offset + length + rest) == count s) ≡ b) → Maybe (Within s start length)
        check true p = just (within offset rest begins (same _ _ p))
        check false _ = nothing
    decide : Nat → Maybe (Within s start length)
    decide offset = check ((inside s + offset) == start) refl
      where
        check : ∀ b → @0 (((inside s + offset) == start) ≡ b) → Maybe (Within s start length)
        check true p = ending offset (same _ _ p)
        check false _ = nothing

hostStart : ∀ {s start length} → Within s start length → Nat
hostStart {s} w = host s + Within.offset w

-- A volume reaches a Pod's IDs only if kubelet has assigned an exposed slot
-- to this Pod and no other Pod still holds a volume there.
data Assignment : Set where
  unassigned assigned : Assignment

data Verdict : Set where
  wait map refuse : Verdict

admit : Assignment → (exposed : Bool) → (vacant : Bool) → Verdict
admit unassigned _ _ = wait
admit assigned true true = map
admit assigned _ _ = refuse

@0 early : ∀ exposed vacant → admit unassigned exposed vacant ≡ wait
early _ _ = refl

@0 foreign-range : ∀ vacant → admit assigned false vacant ≡ refuse
foreign-range true = refl
foreign-range false = refl

@0 exclusive : ∀ exposed → admit assigned exposed false ≡ refuse
exclusive true = refl
exclusive false = refl

-- Unstaging may withdraw a failed publication or the grant of a Pod
-- that kubelet forgot. A placeholder counts as a publication too.
withdraw : (placeholder mounted present : Bool) → Bool
withdraw false false _ = true
withdraw _ _ true = false
withdraw _ _ false = true

@0 pending : ∀ mounted → withdraw true mounted true ≡ false
pending true = refl
pending false = refl

@0 published : ∀ placeholder → withdraw placeholder true true ≡ false
published true = refl
published false = refl

-- The driver may forget a volume only once no Pod on the worker has it.
unstage : (granted : Bool) → Bool
unstage granted with granted
... | true = false
... | false = true

@0 retained : unstage true ≡ false
retained = refl
