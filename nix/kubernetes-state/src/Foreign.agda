{-# OPTIONS --erasure #-}
module Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.String using (String)
import Kernel

{-# FOREIGN GHC import qualified Kinds as T #-}
{-# FOREIGN GHC import qualified Rollback as R #-}

prune : Bool → Bool → Bool → Bool → Bool
prune = Kernel.prune
{-# COMPILE GHC prune as prune #-}

removable : Bool → Bool → Bool → Bool
removable = Kernel.removable
{-# COMPILE GHC removable as removable #-}

recreate : Bool → Bool → Bool → Bool → Bool → Bool
recreate = Kernel.recreate
{-# COMPILE GHC recreate as recreate #-}

data Point : Set where
  standing former lost unknown : Point
{-# COMPILE GHC Point = data R.Point (R.Standing | R.Former | R.Lost | R.Unknown) #-}

private
  pointOut : Kernel.Point → Point
  pointOut Kernel.standing = standing
  pointOut Kernel.former = former
  pointOut Kernel.lost = lost
  pointOut Kernel.unknown = unknown

  pointIn : Point → Kernel.Point
  pointIn standing = Kernel.standing
  pointIn former = Kernel.former
  pointIn lost = Kernel.lost
  pointIn unknown = Kernel.unknown

point : Bool → Bool → Bool → Point
point kept written recovered = pointOut (Kernel.point kept written recovered)
{-# COMPILE GHC point as point #-}

restores : Point → Bool
restores p = Kernel.restores (pointIn p)
{-# COMPILE GHC restores as restores #-}

record Kind : Set where
  constructor kind
  field
    version name plural : String
{-# COMPILE GHC Kind = data T.Kind (T.Kind) #-}

private
  kindsOut : List Kernel.Kind → List Kind
  kindsOut [] = []
  kindsOut (Kernel.kind v n p ∷ ks) = kind v n p ∷ kindsOut ks

kinds : List Kind
kinds = kindsOut Kernel.kinds
{-# COMPILE GHC kinds as kinds #-}
