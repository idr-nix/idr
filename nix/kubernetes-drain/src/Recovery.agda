{-# OPTIONS --erasure #-}

-- A lost reply leaves the durable phase unchanged. Choose an action from
-- that phase and the generation actually found, even during rollback.
module Recovery where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
{-# FOREIGN GHC import qualified Lock #-}

data Stage : Set where
  acquiring draining closed opening retiring : Stage
{-# COMPILE GHC Stage = data Lock.Stage (Lock.Acquiring | Lock.Draining | Lock.Closed | Lock.Opening | Lock.Retiring) #-}

data Decision : Set where
  resumeParts retire reopen selectLive refuseOpen confirmTarget
    confirmPrior confirmLive waitSwitch cancel cancelLive refuseCancel : Decision
{-# COMPILE GHC Decision = data Lock.Decision (Lock.ResumeParts | Lock.RetirePart | Lock.Reopen | Lock.SelectLive | Lock.RefuseOpen | Lock.ConfirmTarget | Lock.ConfirmPrior | Lock.ConfirmLive | Lock.WaitSwitch | Lock.CancelPart | Lock.CancelLive | Lock.RefuseCancel) #-}

beforeStop : (restarted coupled target previous : Bool) → Decision
beforeStop _ true _ true = cancel
beforeStop _ false true _ = cancel
beforeStop true _ _ _ = cancelLive
beforeStop false _ _ _ = refuseCancel

recover : Stage → (shutdown several restarted moved coupled target previous : Bool) → Decision
recover acquiring _ _ r _ c t p = beforeStop r c t p
recover draining _ _ r _ c t p = beforeStop r c t p
recover retiring _ _ _ _ _ _ _ = retire
recover opening true true _ _ _ _ _ = resumeParts
recover opening _ _ _ false _ _ _ = reopen
recover opening true _ _ true _ _ _ = selectLive
recover opening false _ true true _ _ _ = selectLive
recover opening false _ false true _ _ _ = refuseOpen
recover closed true _ _ _ _ _ _ = resumeParts
recover closed false _ true _ _ true _ = confirmTarget
recover closed false _ true _ true false true = confirmPrior
recover closed false _ true _ _ false _ = confirmLive
recover closed false _ false _ false true _ = confirmTarget
recover closed false _ false _ _ _ _ = waitSwitch
{-# COMPILE GHC recover as recover #-}

-- The switch can still run on this boot. No retry may start the
-- kubelet while that transaction owns the stopped worker.
@0 fenced : ∀ many target previous →
  recover closed false many false false true target previous ≡ waitSwitch
fenced _ _ _ = refl

-- After a crash in rollback, the saved selection belongs to the old
-- generation. The next durable transition records that generation before
-- any kubelet starts. Another crash then continues opening it.
@0 rollback : ∀ many →
  recover closed false many true false true false true ≡ confirmPrior
rollback _ = refl

@0 reopen-prior : ∀ many restarted c p →
  recover opening false many restarted false c true p ≡ reopen
reopen-prior _ _ _ _ = refl

@0 no-cross-generation : ∀ many c t p →
  recover opening false many false true c t p ≡ refuseOpen
no-cross-generation _ _ _ _ = refl

@0 retirement-final : ∀ s m r d c t p →
  recover retiring s m r d c t p ≡ retire
retirement-final _ _ _ _ _ _ _ = refl

-- One journal records all the returning clusters. A transition changes
-- only the cluster whose controller answered.
data Position : Set where
  parked starting finished invalid : Position
{-# COMPILE GHC Position = data Lock.Position (Lock.ParkedPart | Lock.Starting | Lock.Finished | Lock.Invalid) #-}

advance : (same start : Bool) → Position → Position
advance false _ phase = phase
advance true true parked = starting
advance true false starting = finished
advance true _ _ = invalid
{-# COMPILE GHC advance as advance #-}

@0 independent : ∀ phase → advance false false (advance false true phase) ≡ phase
independent _ = refl

@0 cannot-lose-parked : advance true false parked ≡ invalid
cannot-lose-parked = refl

@0 resumed : ∀ restarted moved c t p →
  recover opening true true restarted moved c t p ≡ resumeParts
resumed _ _ _ _ _ = refl

@0 completes : advance true false (advance true true parked) ≡ finished
completes = refl
