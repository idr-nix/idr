{-# OPTIONS --erasure #-}

-- The kernel's function under a stable Haskell name.
module IDR.Sip.Rtpengine.Foreign where

open import Agda.Builtin.Nat using (Nat)
import IDR.Sip.Rtpengine.Kernel as K

retryAfter : Nat → Nat
retryAfter = K.retryAfter
{-# COMPILE GHC retryAfter as retryAfter #-}
