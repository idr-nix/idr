{-# OPTIONS --safe --erasure #-}

-- Which declaration the instances of a mesh service follow: the one that an
-- instance received last. Each instance notes when it first saw its own; the
-- service keeps the newest in a shared value, which an instance replaces only
-- with a declaration noted later. An instance applies its declaration only
-- while it is the stored one.
module IDR.Mesh.Declaration.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; _<_)

-- The shared value as this instance finds it.
data Stored : Set where
  -- No value, or one that the mesh delivers in a format of another version.
  absent : Stored
  -- A value that is no declaration, which any declaration replaces.
  damaged : Stored
  -- This instance's own declaration, whenever any instance noted it.
  own : Stored
  -- Another declaration, noted at this time.
  other : Nat → Stored

data Decision : Set where
  -- The service follows this instance's declaration.
  current : Decision
  -- It follows a declaration noted no earlier than this instance's.
  superseded : Decision
  -- This instance proposes its declaration, noted at its time.
  propose : Decision

-- With the time at which this instance first saw its declaration.
decide : Nat → Stored → Decision
decide _ absent = propose
decide _ damaged = propose
decide _ own = current
decide noted (other since) with since < noted
... | true = propose
... | false = superseded

-- An instance applies only the stored declaration, its own.
@0 current-is-own : ∀ noted stored → decide noted stored ≡ current → stored ≡ own
current-is-own _ own refl = refl
current-is-own _ absent ()
current-is-own _ damaged ()
current-is-own noted (other since) decided with since < noted
current-is-own _ (other _) () | true
current-is-own _ (other _) () | false

-- An instance replaces another declaration only with one noted later, so
-- that the stored time never goes back: a machine that missed a deployment
-- cannot take a newer declaration back.
@0 replaces-only-older : ∀ noted since → decide noted (other since) ≡ propose → (since < noted) ≡ true
replaces-only-older noted since decided with since < noted
... | true = refl
replaces-only-older _ _ () | false

-- A declaration noted no earlier than this instance's stays.
@0 newer-stays : ∀ noted since → (since < noted) ≡ false → decide noted (other since) ≡ superseded
newer-stays noted since older with since < noted
newer-stays _ _ () | true
... | false = refl

-- What a unit of the workload learns: whether the service follows this
-- instance's declaration, from the stored value, and whether both are known:
-- the value read from etcd since the workload's namespace came up, and the
-- instance's declaration recorded by the machine for the unit's file.
data Answer : Set where
  follows : Answer
  another : Answer
  unknown : Answer

answer : Bool → Stored → Answer
answer false _ = unknown
answer true own = follows
answer true _ = another

-- An instance applies only by a value known to be fresh, its own
-- declaration: a value that it saw before a restart, which may be older than
-- one that another machine stored meanwhile, never makes it apply.
@0 follows-is-fresh : ∀ fresh stored → answer fresh stored ≡ follows → fresh ≡ true
follows-is-fresh true _ _ = refl
follows-is-fresh false _ ()

@0 follows-is-own : ∀ fresh stored → answer fresh stored ≡ follows → stored ≡ own
follows-is-own true own _ = refl
follows-is-own true absent ()
follows-is-own true damaged ()
follows-is-own true (other _) ()
follows-is-own false _ ()
