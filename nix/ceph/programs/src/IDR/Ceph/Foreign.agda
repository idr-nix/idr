{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is bound to its Haskell twin in IDR.Ceph.Types. The kernel's actions are
-- indexed by the resource's class; here each class has its own type, which
-- has only the actions of that class.
module IDR.Ceph.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Nat using (Nat)
import IDR.Ceph.Kernel as K

{-# FOREIGN GHC import qualified IDR.Ceph.Types as T #-}

data Removable : Set where
  none create update remove : Removable
{-# COMPILE GHC Removable = data T.Removable (T.RemovableNone | T.RemovableCreate | T.RemovableUpdate | T.Remove) #-}

data Closable : Set where
  none create update close : Closable
{-# COMPILE GHC Closable = data T.Closable (T.ClosableNone | T.ClosableCreate | T.ClosableUpdate | T.Close) #-}

data Kept : Set where
  none create update : Kept
{-# COMPILE GHC Kept = data T.Kept (T.KeptNone | T.KeptCreate | T.KeptUpdate) #-}

data Label : Set where
  unlabelled own unfinished foreign : Label
{-# COMPILE GHC Label = data T.Label (T.Unlabelled | T.Own | T.Unfinished | T.Foreign) #-}

data Device : Set where
  format adopt refuse : Device
{-# COMPILE GHC Device = data T.Device (T.Format | T.Adopt | T.Refuse) #-}

private
  removableOut : K.Action K.removable → Removable
  removableOut K.none = none
  removableOut K.create = create
  removableOut K.update = update
  removableOut K.remove = remove

  closableOut : K.Action K.closable → Closable
  closableOut K.none = none
  closableOut K.create = create
  closableOut K.update = update
  closableOut K.close = close

  keptOut : K.Action K.kept → Kept
  keptOut K.none = none
  keptOut K.create = create
  keptOut K.update = update

  labelIn : Label → K.Label
  labelIn unlabelled = K.unlabelled
  labelIn own = K.own
  labelIn unfinished = K.unfinished
  labelIn foreign = K.foreign

  deviceOut : K.Device → Device
  deviceOut K.format = format
  deviceOut K.adopt = adopt
  deviceOut K.refuse = refuse

decideRemovable : Bool → Bool → Bool → Removable
decideRemovable d p s = removableOut (K.decide K.removable d p s)
{-# COMPILE GHC decideRemovable as decideRemovable #-}

decideClosable : Bool → Bool → Bool → Closable
decideClosable d p s = closableOut (K.decide K.closable d p s)
{-# COMPILE GHC decideClosable as decideClosable #-}

decideKept : Bool → Bool → Bool → Kept
decideKept d p s = keptOut (K.decide K.kept d p s)
{-# COMPILE GHC decideKept as decideKept #-}

leaves : Nat → Nat → Bool → Bool
leaves = K.leaves
{-# COMPILE GHC leaves as leaves #-}

mayReserve : Bool → Bool → Bool
mayReserve = K.mayReserve
{-# COMPILE GHC mayReserve as mayReserve #-}

decideSlot : Bool → Label → Bool → Device
decideSlot ready l b = deviceOut (K.commission ready (K.decideDevice (labelIn l) b))
{-# COMPILE GHC decideSlot as decideSlot #-}

decideDevice : Label → Bool → Device
decideDevice = decideSlot Bool.false
{-# COMPILE GHC decideDevice as decideDevice #-}

data Lock : Set where
  take held wait : Lock
{-# COMPILE GHC Lock = data T.Lock (T.Take | T.Held | T.Wait) #-}

private
  lockOut : K.Lock → Lock
  lockOut K.take = take
  lockOut K.held = held
  lockOut K.wait = wait

decideLock : Bool → Bool → Bool → Lock
decideLock p m e = lockOut (K.decideLock p m e)
{-# COMPILE GHC decideLock as decideLock #-}
