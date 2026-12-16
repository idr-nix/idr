{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Maybe using (Maybe)
open import Agda.Builtin.String using (String)
import Policy

scan : String → Bool → Bool → Maybe Bool
scan = Policy.scan
{-# COMPILE GHC scan as scan #-}

release : Bool → Bool → Bool → Bool
release = Policy.release
{-# COMPILE GHC release as release #-}
