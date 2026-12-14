{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
import Policy

permit : Bool → Bool → Bool → Bool
permit = Policy.permit
{-# COMPILE GHC permit as permit #-}
