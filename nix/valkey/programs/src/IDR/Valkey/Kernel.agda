{-# OPTIONS --safe --erasure #-}

-- The start decisions of a member of a Sentinel deployment, from facts that
-- the Haskell side gathers: which primary its Sentinel monitors when it has
-- no state of its own, and in which role its server starts.
module IDR.Valkey.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

-- The Sentinels' answer with the highest configuration epoch: none, a
-- primary at another member, or at this one, with whether they know of a
-- replica.
data Answer : Set where
  none another : Answer
  me : Bool → Answer

-- Whether the member's directory holds data.
data Found : Set where
  empty present : Found

-- Whether the Sentinel's file monitors a primary already.
data State : Set where
  fresh kept : State

data Seed : Set where
  -- The primary that the file names.
  keep : Seed
  -- The primary that the answer names.
  follow : Seed
  -- This member.
  self : Seed
  -- Ask again.
  wait : Seed

-- The last argument tells whether this member starts a new deployment.
seed : State → Answer → Found → Bool → Seed
seed kept _ _ _ = keep
seed fresh another _ _ = follow
seed fresh (me _) _ _ = follow
seed fresh none present _ = self
seed fresh none empty true = self
seed fresh none empty false = wait

data Role : Set where
  primary replica : Role
  -- Until the answer names another member, after a failover.
  wait : Role

-- The caller checks agreement among the declared voters. A primary
-- without data needs unanimous confirmation of initial formation.
role : Bool → Answer → Found → Role
role false _ _ = wait
role true another _ = replica
role true (me _) present = primary
role true (me false) empty = primary
role true (me true) empty = wait
role true none _ = wait

unconfirmed-waits : ∀ a f → role false a f ≡ wait
unconfirmed-waits _ _ = refl

primary-without-data : ∀ c a → role c a empty ≡ primary → c ≡ true × a ≡ me false
primary-without-data false _ ()
primary-without-data true (me false) refl = refl , refl
primary-without-data true (me true) ()
primary-without-data true another ()
primary-without-data true none ()

another-followed : ∀ f → role true another f ≡ replica
another-followed _ = refl

-- A Sentinel monitors its own member without data only as the first
-- primary of a new deployment: without state, and with no answer.
self-without-data : ∀ s a i → seed s a empty i ≡ self → s ≡ fresh × a ≡ none × i ≡ true
self-without-data fresh none true refl = refl , (refl , refl)
self-without-data fresh none false ()
self-without-data fresh another _ ()
self-without-data fresh (me _) _ ()
self-without-data kept _ _ ()
