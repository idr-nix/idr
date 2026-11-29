{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Sip.Types.
module IDR.Sip.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.Sip.Kernel as K

{-# FOREIGN GHC import qualified IDR.Sip.Types as T #-}

data Slotting : Set where
  start stopOldest hold idle : Slotting
{-# COMPILE GHC Slotting = data T.Slotting (T.Start | T.StopOldest | T.Hold | T.Idle) #-}

private
  slottingOut : K.Slotting → Slotting
  slottingOut K.start = start
  slottingOut K.stopOldest = stopOldest
  slottingOut K.hold = hold
  slottingOut K.idle = idle

decideSlot : Bool → Bool → Bool → Bool → Slotting
decideSlot r f s d = slottingOut (K.decideSlot r f s d)
{-# COMPILE GHC decideSlot as decideSlot #-}

drained : Bool → Bool → Bool → Bool → Bool
drained = K.drained
{-# COMPILE GHC drained as drained #-}
