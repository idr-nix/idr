{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Agentgateway.Supervisor.Types.
module IDR.Agentgateway.Supervisor.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.Agentgateway.Supervisor.Kernel as K

{-# FOREIGN GHC import qualified IDR.Agentgateway.Supervisor.Types as T #-}

data Launch : Set where
  nothing served launch retire later : Launch
{-# COMPILE GHC Launch = data T.Launch (T.NoLaunch | T.Served | T.Launch | T.Retire | T.Later) #-}

data Progress : Set where
  started abandon wait : Progress
{-# COMPILE GHC Progress = data T.Progress (T.Started | T.Abandon | T.Wait) #-}

data Role : Set where
  abandoned starting newest older : Role
{-# COMPILE GHC Role = data T.Role (T.Abandoned | T.Starting | T.Newest | T.Older) #-}

data Exit : Set where
  failService refuse : Exit
  stopService : Bool → Exit
  report ignore : Exit
{-# COMPILE GHC Exit = data T.Exit (T.FailService | T.Refuse | T.StopService | T.Report | T.Ignore) #-}

private
  launchOut : K.Launch → Launch
  launchOut K.nothing = nothing
  launchOut K.served = served
  launchOut K.launch = launch
  launchOut K.retire = retire
  launchOut K.later = later

  progressOut : K.Progress → Progress
  progressOut K.started = started
  progressOut K.abandon = abandon
  progressOut K.wait = wait

  roleIn : Role → K.Role
  roleIn abandoned = K.abandoned
  roleIn starting = K.starting
  roleIn newest = K.newest
  roleIn older = K.older

  exitOut : K.Exit → Exit
  exitOut K.failService = failService
  exitOut K.refuse = refuse
  exitOut (K.stopService success) = stopService success
  exitOut K.report = report
  exitOut K.ignore = ignore

decideLaunch : Bool → Bool → Bool → Bool → Bool → Bool → Bool → Launch
decideLaunch p s c o i r t = launchOut (K.decideLaunch p s c o i r t)
{-# COMPILE GHC decideLaunch as decideLaunch #-}

decideProgress : Bool → Bool → Bool → Progress
decideProgress s a o = progressOut (K.decideProgress s a o)
{-# COMPILE GHC decideProgress as decideProgress #-}

decideExit : Role → Bool → Bool → Bool → Exit
decideExit r a o t = exitOut (K.decideExit (roleIn r) a o t)
{-# COMPILE GHC decideExit as decideExit #-}
