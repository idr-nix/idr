{-# OPTIONS --erasure #-}

-- The kernels' types and functions under stable Haskell names, each type
-- bound to its Haskell twin in IDR.Valkey.Kernel.Types.
module IDR.Valkey.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat)
import IDR.Valkey.Kernel as K
import IDR.Valkey.Formation as F

{-# FOREIGN GHC import qualified IDR.Valkey.Kernel.Types as T #-}

data Answer : Set where
  none another : Answer
  me : Bool → Answer
{-# COMPILE GHC Answer = data T.Answer (T.NoAnswer | T.Another | T.Me) #-}

data Found : Set where
  empty present : Found
{-# COMPILE GHC Found = data T.Found (T.Empty | T.Present) #-}

data State : Set where
  fresh kept : State
{-# COMPILE GHC State = data T.State (T.Fresh | T.Kept) #-}

data Seed : Set where
  keep follow self wait : Seed
{-# COMPILE GHC Seed = data T.Seed (T.Keep | T.Follow | T.Self | T.WaitForPeers) #-}

data Role : Set where
  primary replica wait : Role
{-# COMPILE GHC Role = data T.Role (T.Primary | T.Replica | T.WaitForFailover) #-}

private
  answerIn : Answer → K.Answer
  answerIn none = K.none
  answerIn another = K.another
  answerIn (me r) = K.me r

  foundIn : Found → K.Found
  foundIn empty = K.empty
  foundIn present = K.present

  stateIn : State → K.State
  stateIn fresh = K.fresh
  stateIn kept = K.kept

  seedOut : K.Seed → Seed
  seedOut K.keep = keep
  seedOut K.follow = follow
  seedOut K.self = self
  seedOut K.wait = wait

  roleOut : K.Role → Role
  roleOut K.primary = primary
  roleOut K.replica = replica
  roleOut K.wait = wait

seed : State → Answer → Found → Bool → Seed
seed s a f i = seedOut (K.seed (stateIn s) (answerIn a) (foundIn f) i)
{-# COMPILE GHC seed as seed #-}

role : Bool → Answer → Found → Role
role confirmed a f = roleOut (K.role confirmed (answerIn a) (foundIn f))
{-# COMPILE GHC role as role #-}

data Range : Set where
  range : Nat → Nat → Range
{-# COMPILE GHC Range = data T.Range (T.Range) #-}

data Step : Set where
  followOwner followLeader claim stay wait : Step
{-# COMPILE GHC Step = data T.Step (T.FollowOwner | T.FollowLeader | T.Claim | T.Stay | T.Wait) #-}

private
  rangeIn : Range → F.Range
  rangeIn (range a b) = F.range a b

  rangesIn : List Range → List F.Range
  rangesIn [] = []
  rangesIn (r ∷ rs) = rangeIn r ∷ rangesIn rs

  stepOut : F.Step → Step
  stepOut F.followOwner = followOwner
  stepOut F.followLeader = followLeader
  stepOut F.claim = claim
  stepOut F.stay = stay
  stepOut F.wait = wait

step : Bool → Bool → Bool → Bool → Maybe Range → List Range → Step
step p o l c nothing rs = stepOut (F.step p o l c nothing (rangesIn rs))
step p o l c (just s) rs = stepOut (F.step p o l c (just (rangeIn s)) (rangesIn rs))
{-# COMPILE GHC step as step #-}

canMove : Nat → Nat → Nat → Nat → Bool
canMove = F.canMove
{-# COMPILE GHC canMove as canMove #-}
