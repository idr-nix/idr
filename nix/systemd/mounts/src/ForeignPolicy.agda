{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
import Policy

replace : Bool → Bool → Bool → Bool
replace = Policy.replace
{-# COMPILE GHC replace as replace #-}
