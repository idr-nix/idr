{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Coturn.Types.
module IDR.Coturn.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.Coturn.Kernel as K

{-# FOREIGN GHC import qualified IDR.Coturn.Types as T #-}

data Slotting : Set where
  start stopOldest hold idle : Slotting
{-# COMPILE GHC Slotting = data T.Slotting (T.Start | T.StopOldest | T.Hold | T.Idle) #-}

data Actions : Set where
  actions : Bool → Bool → Bool → Actions
{-# COMPILE GHC Actions = data T.Actions (T.Actions) #-}

private
  slottingOut : K.Slotting → Slotting
  slottingOut K.start = start
  slottingOut K.stopOldest = stopOldest
  slottingOut K.hold = hold
  slottingOut K.idle = idle

decideSlot : Bool → Bool → Bool → Bool → Slotting
decideSlot r f s d = slottingOut (K.decideSlot r f s d)
{-# COMPILE GHC decideSlot as decideSlot #-}

decideChange : Bool → Bool → Bool → Actions
decideChange g f d = let a = K.decideChange g f d in actions (K.newGeneration a) (K.signal a) (K.applyDatabase a)
{-# COMPILE GHC decideChange as decideChange #-}

drained : Bool → Bool → Bool → Bool
drained = K.drained
{-# COMPILE GHC drained as drained #-}

retry : Bool → Bool → Bool → Bool
retry = K.retry
{-# COMPILE GHC retry as retry #-}
