{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)

-- Unknown work and unknown storage are blockers even with the opt-in.
evict : Bool → Bool → Bool → Bool → Bool
evict true true false _ = true
evict true true true allowed = allowed
evict _ _ _ _ = false

@0 unmanaged : ∀ known local allowed → evict false known local allowed ≡ false
unmanaged _ _ _ = refl

@0 unsafe : ∀ managed local allowed → evict managed false local allowed ≡ false
unsafe true _ _ = refl
unsafe false _ _ = refl

@0 protect : ∀ managed known → evict managed known true false ≡ false
protect true true = refl
protect true false = refl
protect false _ = refl

-- A clean shutdown does not trigger a restart under RerunOnFailure.
restartGuest : (shutdownAllowed always : Bool) → Bool
restartGuest true true = true
restartGuest _ _ = false

-- Ordinary Pod exceptions must never let a guest that can move bypass
-- confirmation that the replacement is running.
skipWait : (guest joint confined lacksImage ordinary : Bool) → Bool
skipWait true false confined _ _ = confined
skipWait true true _ _ _ = false
skipWait false _ _ true _ = true
skipWait false _ _ false ordinary = ordinary

data @0 RestartsHere : Bool → Bool → Bool → Bool → Set where
  stays : RestartsHere true true false true

@0 stop-without-successor : ∀ shutdown always joint confined image ordinary →
  restartGuest shutdown always ≡ true →
  skipWait true joint confined image ordinary ≡ true →
  RestartsHere shutdown always joint confined
stop-without-successor true true false true _ _ _ _ = stays

-- An outstanding or ambiguous eviction cannot be cancelled.
release : Bool → Bool → Bool → Bool → Bool
release true true true false = true
release _ _ _ _ = false

@0 exclusive : ∀ ready owned pending → release false ready owned pending ≡ false
exclusive _ _ _ = refl

@0 keep : ∀ mine ready owned → release mine ready owned true ≡ false
keep true true true = refl
keep true true false = refl
keep true false _ = refl
keep false _ _ = refl

-- Neither a cluster default nor the VM's intent establishes live capability.
migrate : Bool → Bool → Bool → Bool
migrate true true true = true
migrate _ _ _ = false

@0 explicit : ∀ capable locked → migrate false capable locked ≡ false
explicit _ _ = refl

@0 capable : ∀ requested locked → migrate requested false locked ≡ false
capable false _ = refl
capable true _ = refl

@0 locked : ∀ requested live → migrate requested live false ≡ false
locked false _ = refl
locked true false = refl
locked true true = refl

data Place : Set where
  elsewhere same : Place

-- Whether a successor can open a raw block volume while the old Pod still
-- has it open. An exclusive attachment prevents it on another worker. On the
-- same worker, the successor has to start after the old Pod, or stay away.
overlaps : (exclusive apart : Bool) → Place → Bool
overlaps false _ elsewhere = true
overlaps _ false same = true
overlaps _ _ _ = false

handover : (exclusive apart : Bool) → Bool
handover true true = true
handover _ _ = false

@0 single : ∀ exclusive apart place → handover exclusive apart ≡ true → overlaps exclusive apart place ≡ false
single true true elsewhere _ = refl
single true true same _ = refl
single true false _ ()
single false _ _ ()

-- A member is a controller UID (also the Pod name for a StatefulSet).
-- Only ReplicaSets with a common controlling Deployment can substitute
-- for each other. Fresh excludes earlier replicas and earlier moves.
successor : (fresh sameMember sameDeployment : Bool) → Bool
successor true true _ = true
successor true _ true = true
successor _ _ _ = false

-- A cancel or a rollback can have to reopen the worker for the Pod to run.
settled : (gone required ready recovering : Bool) → Bool
settled true false _ _ = true
settled true true true _ = true
settled true true false recovering = recovering
settled false _ _ _ = false

@0 still-running : ∀ required ready recovering → settled false required ready recovering ≡ false
still-running _ _ _ = refl

@0 new-pod : ∀ member deployment → settled true true (successor false member deployment) false ≡ false
new-pod _ _ = refl

@0 same-workload : ∀ fresh → settled true true (successor fresh false false) false ≡ false
same-workload false = refl
same-workload true = refl

@0 rollout : settled true true (successor true false true) false ≡ true
rollout = refl

-- The drain and a Pod replacement occupy different fields of the same
-- object. Both writers name the version they checked.
free : (draining replacing : Bool) → Bool
free false false = true
free _ _ = false

owns : (sameBefore sameAfter draining replacing : Bool) → Bool
owns true true true _ = true
owns true true false r = free false r
owns _ _ _ _ = false

@0 no-replacement-during-drain : ∀ r → free true r ≡ false
no-replacement-during-drain _ = refl

@0 no-second-replacement : ∀ d → free d true ≡ false
no-second-replacement false = refl
no-second-replacement true = refl

@0 no-drain-during-replacement : ∀ before after → owns before after false true ≡ false
no-drain-during-replacement true true = refl
no-drain-during-replacement true false = refl
no-drain-during-replacement false _ = refl

@0 foreign-holder : ∀ after d r → owns false after d r ≡ false
foreign-holder _ _ _ = refl

@0 no-transfer : ∀ before d r → owns before false d r ≡ false
no-transfer true _ _ = refl
no-transfer false _ _ = refl
