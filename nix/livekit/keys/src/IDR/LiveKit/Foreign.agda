{-# OPTIONS --erasure #-}

module IDR.LiveKit.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List)
open import Agda.Builtin.Nat using (Nat)
import IDR.LiveKit.Kernel as K

complete : Nat → List Bool → Bool
complete = K.complete
{-# COMPILE GHC complete as complete #-}

useCurrent : Bool → Bool → Bool → Bool
useCurrent = K.useCurrent
{-# COMPILE GHC useCurrent as useCurrent #-}
