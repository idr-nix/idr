{-# OPTIONS --safe --erasure #-}

-- The decisions of a RustFS cluster that its safety rests on: which waiting
-- members a pool takes, and what the member that holds the lease does next
-- for a pool that joins.
module IDR.RustFS.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _==_)

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

data _⊎_ (A B : Set) : Set where
  left : A → A ⊎ B
  right : B → A ⊎ B

infixr 5 _∨_
_∨_ : Bool → Bool → Bool
true ∨ _ = true
false ∨ b = b

-- Machines are numbered.
among : Nat → List Nat → Bool
among _ [] = false
among m (x ∷ xs) = (m == x) ∨ among m xs

-- For the machines of the members that wait, in their order: whether each
-- gets a place, of at most `need` places and never on a machine that has a
-- member of the pool already.
choose : (need : Nat) (taken waiting : List Nat) → List Bool
choose zero _ _ = []
choose (suc _) _ [] = []
choose (suc n) taken (m ∷ ms) with among m taken
... | true = false ∷ choose (suc n) taken ms
... | false = true ∷ choose n (m ∷ taken) ms

chosen : List Nat → List Bool → List Nat
chosen [] _ = []
chosen (_ ∷ _) [] = []
chosen (m ∷ ms) (true ∷ bs) = m ∷ chosen ms bs
chosen (_ ∷ ms) (false ∷ bs) = chosen ms bs

-- Machines that differ from one another and from those taken.
data Apart (taken : List Nat) : List Nat → Set where
  none : Apart taken []
  next : ∀ {m ms} → among m taken ≡ false → Apart (m ∷ taken) ms → Apart taken (m ∷ ms)

-- No two members of a pool share a machine: neither as the pool forms, nor
-- when a member takes the place that another left.
spread : ∀ need taken ms → Apart taken (chosen ms (choose need taken ms))
spread zero _ [] = none
spread zero _ (_ ∷ _) = none
spread (suc _) _ [] = none
spread (suc n) taken (m ∷ ms) with among m taken in eq
... | true = spread (suc n) taken ms
... | false = next eq (spread n (m ∷ taken) ms)

-- The pool that joins a running cluster: while the cluster serves without
-- it, and once the cluster has begun to take it up. A member that restarts
-- starts with the pools that the stage tells.
data Stage : Set where
  joining committing : Stage

data Step : Set where
  -- Close the cluster's topology for the change.
  enter : Step
  -- Ask whether every member of the new topology is ready for it.
  check : Step
  -- Have the running members take the new topology.
  apply : Step
  -- Open the topology again and try later.
  abort : Step
  -- Tell the members to start with the new pool from now on.
  commit : Step
  -- Count the pool as serving.
  finish : Step
  -- Let the members that restart catch up.
  wait : Step

-- Whether the topology is closed for the change, whether a change waits for
-- members to take it, the answer to `check` if it was asked, whether this
-- member serves the new topology, and whether every member does.
step : Stage → (closed waiting : Bool) → Maybe Bool → (taken served : Bool) → Step
step joining _ true _ _ _ = commit
step joining _ false _ true true = finish
step joining _ false _ true false = commit
step joining false false _ false _ = enter
step joining true false nothing false _ = check
step joining true false (just true) false _ = apply
step joining true false (just false) false _ = abort
step committing _ _ _ _ true = finish
step committing _ true _ _ false = apply
step committing true false _ _ false = apply
step committing false false _ true false = wait
step committing false false _ false false = enter

-- The stage tells the new topology only once the cluster has left the old
-- one: a member that restarts before that starts as the others still serve,
-- and none of them waits for a change that the others cannot make with it.
commits-taken : ∀ s c w r t v → step s c w r t v ≡ commit → s ≡ joining × ((w ≡ true) ⊎ (t ≡ true))
commits-taken joining false true _ _ _ _ = refl , left refl
commits-taken joining true true _ _ _ _ = refl , left refl
commits-taken joining false false _ true true ()
commits-taken joining true false _ true true ()
commits-taken joining false false _ true false _ = refl , right refl
commits-taken joining true false _ true false _ = refl , right refl
commits-taken joining false false _ false _ ()
commits-taken joining true false nothing false _ ()
commits-taken joining true false (just true) false _ ()
commits-taken joining true false (just false) false _ ()
commits-taken committing _ _ _ _ true ()
commits-taken committing false true _ _ false ()
commits-taken committing true true _ _ false ()
commits-taken committing true false _ _ false ()
commits-taken committing false false _ true false ()
commits-taken committing false false _ false false ()

-- The running members leave the topology that they serve only when every
-- member of the new one is ready for it, or to finish a change underway.
applies-ready : ∀ c w r t v → step joining c w r t v ≡ apply → c ≡ true × w ≡ false × r ≡ just true
applies-ready false true _ _ _ ()
applies-ready true true _ _ _ ()
applies-ready false false _ true true ()
applies-ready true false _ true true ()
applies-ready false false _ true false ()
applies-ready true false _ true false ()
applies-ready false false _ false _ ()
applies-ready true false nothing false _ ()
applies-ready true false (just true) false _ _ = refl , refl , refl
applies-ready true false (just false) false _ ()

-- A change that members have begun to take is never given up.
aborts-untouched : ∀ s c w r t v → step s c w r t v ≡ abort → s ≡ joining × w ≡ false × t ≡ false
aborts-untouched joining false true _ _ _ ()
aborts-untouched joining true true _ _ _ ()
aborts-untouched joining false false _ true true ()
aborts-untouched joining true false _ true true ()
aborts-untouched joining false false _ true false ()
aborts-untouched joining true false _ true false ()
aborts-untouched joining false false _ false _ ()
aborts-untouched joining true false nothing false _ ()
aborts-untouched joining true false (just true) false _ ()
aborts-untouched joining true false (just false) false _ _ = refl , refl , refl
aborts-untouched committing _ _ _ _ true ()
aborts-untouched committing false true _ _ false ()
aborts-untouched committing true true _ _ false ()
aborts-untouched committing true false _ _ false ()
aborts-untouched committing false false _ true false ()
aborts-untouched committing false false _ false false ()

-- A pool counts as serving only when every member serves it.
finishes-served : ∀ s c w r t v → step s c w r t v ≡ finish → v ≡ true
finishes-served joining false true _ _ _ ()
finishes-served joining true true _ _ _ ()
finishes-served joining false false _ true true _ = refl
finishes-served joining true false _ true true _ = refl
finishes-served joining false false _ true false ()
finishes-served joining true false _ true false ()
finishes-served joining false false _ false _ ()
finishes-served joining true false nothing false _ ()
finishes-served joining true false (just true) false _ ()
finishes-served joining true false (just false) false _ ()
finishes-served committing _ _ _ _ true _ = refl
finishes-served committing false true _ _ false ()
finishes-served committing true true _ _ false ()
finishes-served committing true false _ _ false ()
finishes-served committing false false _ true false ()
finishes-served committing false false _ false false ()
