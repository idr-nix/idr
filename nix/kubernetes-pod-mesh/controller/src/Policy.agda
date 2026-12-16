{-# OPTIONS --safe --erasure #-}

-- The turns of a coordinated reload and the end of a withdrawn binding.
module Policy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)

-- A namespace administrator must stay inside both lists of the template.
-- Only the cluster declaration may allow raw sockets.
permits : (declared namespace credentials noRaw : Bool) → Bool
permits true _ _ _ = true
permits false true true true = true
permits _ _ _ _ = false

@0 listed-namespace : ∀ c r → permits false false c r ≡ false
listed-namespace _ _ = refl

@0 listed-credentials : ∀ n r → permits false n false r ≡ false
listed-credentials false _ = refl
listed-credentials true _ = refl

@0 raw-needs-declaration : ∀ n c → permits false n c false ≡ false
raw-needs-declaration false _ = refl
raw-needs-declaration true false = refl
raw-needs-declaration true true = refl

-- A replacement cannot race a reload turn or another replacement of
-- the same workload.
replace : (decided observed reloading busy : Bool) → Bool
replace true true false false = true
replace _ _ _ _ = false

@0 undecided : ∀ o r b → replace false o r b ≡ false
undecided _ _ _ = refl

@0 incomplete : ∀ d r b → replace d false r b ≡ false
incomplete false _ _ = refl
incomplete true _ _ = refl

@0 no-replacement-during-reload : ∀ d o b → replace d o true b ≡ false
no-replacement-during-reload false _ _ = refl
no-replacement-during-reload true false _ = refl
no-replacement-during-reload true true _ = refl

@0 one-per-workload : ∀ d o r → replace d o r true ≡ false
one-per-workload false _ _ = refl
one-per-workload true false _ = refl
one-per-workload true true false = refl
one-per-workload true true true = refl

-- What became of the replica that holds the turn. `expired` covers a lost
-- worker and an answer that never came.
data Outcome : Set where
  waiting succeeded failed gone expired : Outcome

data Turn : Set where
  free held stopped : Turn

settle : Outcome → Turn
settle waiting = held
settle succeeded = free
settle failed = stopped
settle gone = free
settle expired = stopped

-- A stopped rotation goes on when the same replica proves the credential,
-- a deployment asks again, or a new application version replaced everyone.
resume : Bool → Bool → Bool → Turn
resume false false false = stopped
resume _ _ _ = free

grant : Turn → Bool → Bool → Bool
grant free true true = true
grant _ _ _ = false

-- healthy: every replica that changed already is Ready.
@0 exclusive : ∀ healthy pending → grant (settle waiting) healthy pending ≡ false
exclusive _ _ = refl

@0 failure : ∀ healthy pending → grant (settle failed) healthy pending ≡ false
failure _ _ = refl

@0 silence : ∀ healthy pending → grant (settle expired) healthy pending ≡ false
silence _ _ = refl

@0 patient : ∀ healthy pending → grant (resume false false false) healthy pending ≡ false
patient _ _ = refl

@0 unhealthy : ∀ turn pending → grant turn false pending ≡ false
unhealthy free _ = refl
unhealthy held _ = refl
unhealthy stopped _ = refl

-- A binding ends once a complete observation shows no Pod that uses it.
finish : Bool → Bool → Bool
finish true false = true
finish _ _ = false

@0 unobserved : ∀ attached → finish false attached ≡ false
unobserved _ = refl

@0 attached : ∀ complete → finish complete true ≡ false
attached true = refl
attached false = refl
