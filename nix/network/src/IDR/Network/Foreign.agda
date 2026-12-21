{-# OPTIONS --erasure #-}

module IDR.Network.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List)
open import Agda.Builtin.Nat using (Nat)
import IDR.Network.Policy as Policy

rules : {A B : Set} → (A → B) → (A → B) → List A → List B
rules use block xs = Policy.render use block (Policy.compile xs)
{-# COMPILE GHC rules as rules #-}

retire : Bool → Bool → Bool → Bool
retire = Policy.retire
{-# COMPILE GHC retire as retire #-}

tunnelMTU : Nat → Nat → Nat → Nat
tunnelMTU = Policy.tunnelMTU
{-# COMPILE GHC tunnelMTU as tunnelMTU #-}
