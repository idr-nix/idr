{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Maybe using (Maybe)
open import Agda.Builtin.Nat using (Nat)
import Policy

previous : {A : Set} → Bool → Nat → Nat → A → Maybe A → Maybe A
previous = Policy.previous
{-# COMPILE GHC previous as previous #-}
