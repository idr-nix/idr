{-# OPTIONS --erasure #-}

-- The kernel's types and function under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Mesh.Declaration.Types.
module IDR.Mesh.Declaration.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Nat using (Nat)
import IDR.Mesh.Declaration.Kernel as K

{-# FOREIGN GHC import qualified IDR.Mesh.Declaration.Types as T #-}

data Stored : Set where
  absent : Stored
  damaged : Stored
  own : Stored
  other : Nat → Stored
{-# COMPILE GHC Stored = data T.Stored (T.Absent | T.Damaged | T.Own | T.Other) #-}

data Decision : Set where
  current : Decision
  superseded : Decision
  propose : Decision
{-# COMPILE GHC Decision = data T.Decision (T.Current | T.Superseded | T.Propose) #-}

data Answer : Set where
  follows : Answer
  another : Answer
  unknown : Answer
{-# COMPILE GHC Answer = data T.Answer (T.Follows | T.Another | T.Unknown) #-}

private
  storedIn : Stored → K.Stored
  storedIn absent = K.absent
  storedIn damaged = K.damaged
  storedIn own = K.own
  storedIn (other since) = K.other since

  decisionOut : K.Decision → Decision
  decisionOut K.current = current
  decisionOut K.superseded = superseded
  decisionOut K.propose = propose

  answerOut : K.Answer → Answer
  answerOut K.follows = follows
  answerOut K.another = another
  answerOut K.unknown = unknown

decide : Nat → Stored → Decision
decide noted stored = decisionOut (K.decide noted (storedIn stored))
{-# COMPILE GHC decide as decide #-}

answer : Bool → Stored → Answer
answer fresh stored = answerOut (K.answer fresh (storedIn stored))
{-# COMPILE GHC answer as answer #-}
