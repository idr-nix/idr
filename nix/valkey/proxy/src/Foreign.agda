{-# OPTIONS --erasure #-}

module Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Nat using (Nat)
import Agreement

accept : Nat → Nat → Nat → Bool
accept = Agreement.accept
{-# COMPILE GHC accept as accept #-}
