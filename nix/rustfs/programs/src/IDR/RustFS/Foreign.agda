{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names, each type
-- bound to its Haskell twin in IDR.RustFS.Kernel.Types.
module IDR.RustFS.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List)
open import Agda.Builtin.Maybe using (Maybe)
open import Agda.Builtin.Nat using (Nat)
import IDR.RustFS.Kernel as K

{-# FOREIGN GHC import qualified IDR.RustFS.Kernel.Types as T #-}

data Stage : Set where
  joining committing : Stage
{-# COMPILE GHC Stage = data T.Stage (T.Joining | T.Committing) #-}

data Step : Set where
  enter check apply abort commit finish wait : Step
{-# COMPILE GHC Step = data T.Step (T.Enter | T.Check | T.Apply | T.Abort | T.Commit | T.Finish | T.Wait) #-}

private
  stageIn : Stage → K.Stage
  stageIn joining = K.joining
  stageIn committing = K.committing

  stepOut : K.Step → Step
  stepOut K.enter = enter
  stepOut K.check = check
  stepOut K.apply = apply
  stepOut K.abort = abort
  stepOut K.commit = commit
  stepOut K.finish = finish
  stepOut K.wait = wait

choose : Nat → List Nat → List Nat → List Bool
choose = K.choose
{-# COMPILE GHC choose as choose #-}

step : Stage → Bool → Bool → Maybe Bool → Bool → Bool → Step
step s c w r t v = stepOut (K.step (stageIn s) c w r t v)
{-# COMPILE GHC step as step #-}
