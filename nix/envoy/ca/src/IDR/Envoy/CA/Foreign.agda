{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Envoy.CA.Types.
module IDR.Envoy.CA.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe)
open import Agda.Builtin.Nat using (Nat)
import IDR.Envoy.CA.Kernel as K

{-# FOREIGN GHC import qualified IDR.Envoy.CA.Types as T #-}

data Stored : Set where
  missing : Stored
  corrupt : Stored
  present : Nat → List Nat → Stored
{-# COMPILE GHC Stored = data T.Stored (T.Missing | T.Corrupt | T.Present) #-}

data Holding : Set where
  notHeld heldSame heldOther : Holding
{-# COMPILE GHC Holding = data T.Holding (T.NotHeld | T.HeldSame | T.HeldOther) #-}

record Facts : Set where
  constructor facts
  field
    stored : Stored
    adopted : Maybe Nat
    opensCurrent : Bool
    holdings : List Holding
    expiring : Bool
    relied : Bool
{-# COMPILE GHC Facts = data T.Facts (T.Facts) #-}

data Action : Set where
  proposeAdopted : Action
  bootstrap : Action
  repair : Action
  maintain : Bool → Bool → Action
  rotate : Nat → Action
  wait : Nat → Action
  unlisted : Action
{-# COMPILE GHC Action = data T.Action (T.ProposeAdopted | T.Bootstrap | T.Repair | T.Maintain | T.Rotate | T.Wait | T.Unlisted) #-}

private
  storedIn : Stored → K.Stored
  storedIn missing = K.missing
  storedIn corrupt = K.corrupt
  storedIn (present g ss) = K.present g ss

  holdingIn : Holding → K.Holding
  holdingIn notHeld = K.notHeld
  holdingIn heldSame = K.heldSame
  holdingIn heldOther = K.heldOther

  factsIn : Facts → K.Facts
  factsIn (facts s a o hs e r) = K.facts (storedIn s) a o (K.map holdingIn hs) e r

  actionOut : K.Action → Action
  actionOut K.proposeAdopted = proposeAdopted
  actionOut K.bootstrap = bootstrap
  actionOut K.repair = repair
  actionOut (K.maintain remove rekey) = maintain remove rekey
  actionOut (K.rotate i) = rotate i
  actionOut (K.wait i) = wait i
  actionOut K.unlisted = unlisted

decide : Facts → Action
decide f = actionOut (K.decide (factsIn f))
{-# COMPILE GHC decide as decide #-}

valid : List Nat → Bool
valid = K.valid
{-# COMPILE GHC valid as valid #-}

chain : List Nat → Nat → List Nat
chain = K.chain
{-# COMPILE GHC chain as chain #-}

extend : List Nat → Nat → List Nat
extend = K.extend
{-# COMPILE GHC extend as extend #-}
