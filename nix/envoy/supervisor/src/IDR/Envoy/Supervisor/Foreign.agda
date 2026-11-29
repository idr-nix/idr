{-# OPTIONS --erasure #-}

-- The kernel's types and functions under stable Haskell names: each type here
-- is the kernel's, constructor for constructor, bound to its Haskell twin in
-- IDR.Envoy.Supervisor.Types.
module IDR.Envoy.Supervisor.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.Envoy.Supervisor.Kernel as K

{-# FOREIGN GHC import qualified IDR.Envoy.Supervisor.Types as T #-}

data Launch : Set where
  nothing served refused launch later : Launch
{-# COMPILE GHC Launch = data T.Launch (T.NoLaunch | T.Served | T.Refused | T.Launch | T.Later) #-}

data Progress : Set where
  started abandon wait : Progress
{-# COMPILE GHC Progress = data T.Progress (T.Started | T.Abandon | T.Wait) #-}

data Role : Set where
  abandoned starting newest older : Role
{-# COMPILE GHC Role = data T.Role (T.Abandoned | T.Starting | T.Newest | T.Older) #-}

data Exit : Set where
  reuse failService retry stick : Exit
  stopService : Bool → Exit
  report ignore : Exit
{-# COMPILE GHC Exit = data T.Exit (T.Reuse | T.FailService | T.Retry | T.Stick | T.StopService | T.Report | T.Ignore) #-}

private
  launchOut : K.Launch → Launch
  launchOut K.nothing = nothing
  launchOut K.served = served
  launchOut K.refused = refused
  launchOut K.launch = launch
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
  exitOut K.reuse = reuse
  exitOut K.failService = failService
  exitOut K.retry = retry
  exitOut K.stick = stick
  exitOut (K.stopService success) = stopService success
  exitOut K.report = report
  exitOut K.ignore = ignore

decideLaunch : Bool → Bool → Bool → Bool → Bool → Launch
decideLaunch p s c k t = launchOut (K.decideLaunch p s c k t)
{-# COMPILE GHC decideLaunch as decideLaunch #-}

decideProgress : Bool → Bool → Bool → Progress
decideProgress s a o = progressOut (K.decideProgress s a o)
{-# COMPILE GHC decideProgress as decideProgress #-}

decideExit : Role → Bool → Bool → Bool → Exit
decideExit r a o e = exitOut (K.decideExit (roleIn r) a o e)
{-# COMPILE GHC decideExit as decideExit #-}
