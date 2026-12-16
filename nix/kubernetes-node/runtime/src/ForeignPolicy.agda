{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe)
open import Agda.Builtin.Nat using (Nat)
import Policy

-- Additional slots to reserve, zero for none.
growth : Nat → Nat → Nat
growth have required with Policy.change have required
... | Policy.keep = 0
... | Policy.grow n = n
{-# COMPILE GHC growth as growth #-}

{-# FOREIGN GHC import qualified IDR.Worker.Ranges as R #-}
data Range : Set where
  range : Nat → Nat → Range
{-# COMPILE GHC Range = data R.Range (R.Range) #-}

private
  ranges : List Range → List Policy.Range
  ranges [] = []
  ranges (range b n ∷ rs) = Policy.range b n ∷ ranges rs

disjoint : List Range → Bool
disjoint rs = Policy.disjoint 0 (ranges rs)
{-# COMPILE GHC disjoint as disjoint #-}

expose : Nat → Nat → Nat → Maybe Nat
expose = Policy.expose
{-# COMPILE GHC expose as expose #-}

release : Bool → Bool → Bool → Bool → Bool → Bool → Bool
release = Policy.release
{-# COMPILE GHC release as release #-}

start : Bool → Bool → Bool → Bool → Maybe Bool
start = Policy.start
{-# COMPILE GHC start as start #-}

preserves : List Range → List Range → Bool
preserves old new = Policy.preserves (ranges old) (ranges new)
{-# COMPILE GHC preserves as preserves #-}

apart : Range → Range → Bool
apart (range a n) (range b m) = Policy.apart (Policy.range a n) (Policy.range b m)
{-# COMPILE GHC apart as apart #-}
