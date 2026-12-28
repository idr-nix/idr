{-# OPTIONS --erasure #-}

module ForeignAccessPolicy where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Nat using (Nat)
import AccessPolicy

floorFor : Bool → Nat → Nat → Nat → Nat
floorFor = AccessPolicy.floorFor
{-# COMPILE GHC floorFor as floorFor #-}

accept : Nat → Nat → Nat → Bool → Bool
accept = AccessPolicy.accept
{-# COMPILE GHC accept as accept #-}
