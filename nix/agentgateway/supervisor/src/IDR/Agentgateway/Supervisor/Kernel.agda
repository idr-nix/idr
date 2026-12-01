{-# OPTIONS --safe --erasure #-}

-- What the supervisor does with a request to run a configuration, with an
-- agentgateway that is starting, and with one that exited, from facts that
-- the Haskell side gathers. Where processes may overlap, which share the
-- listeners' ports, a new one starts beside the one that serves, which is
-- then told to drain and exit. Where they may not, the serving one drains and
-- exits first.
module IDR.Agentgateway.Supervisor.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

infixr 6 _&&_
_&&_ : Bool → Bool → Bool
true && b = b
false && _ = false

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

-- Requests ---------------------------------------------------------------------

data Launch : Set where
  -- No request waits, or a process is starting: one starts at a time.
  nothing : Launch
  -- The newest process that started runs the request's startup settings.
  served : Launch
  launch : Launch
  -- Processes may not overlap: the serving one is told to exit first.
  retire : Launch
  -- The previous process settles, or exits, first.
  later : Launch

-- `same`: the newest process that started has the request's startup
-- settings. `idle`: no process runs. `retiring`: the serving one was told to
-- exit for this request.
decideLaunch : (pending starting same beside idle retiring settled : Bool) → Launch
decideLaunch false _ _ _ _ _ _ = nothing
decideLaunch true true _ _ _ _ _ = nothing
decideLaunch true false true _ _ _ _ = served
decideLaunch true false false _ true _ _ = launch
decideLaunch true false false true false _ true = launch
decideLaunch true false false true false _ false = later
decideLaunch true false false false false true _ = later
decideLaunch true false false false false false _ = retire

-- A process starts only for a request, while none is starting.
launch-sound : ∀ p s c o i r t → decideLaunch p s c o i r t ≡ launch → (p ≡ true) × (s ≡ false)
launch-sound true false false _ true _ _ refl = refl , refl
launch-sound true false false true false _ true refl = refl , refl
launch-sound false _ _ _ _ _ _ ()
launch-sound true true _ _ _ _ _ ()
launch-sound true false true _ _ _ _ ()
launch-sound true false false true false _ false ()
launch-sound true false false false false true _ ()
launch-sound true false false false false false _ ()

-- Where processes may not overlap, one starts only when none runs.
launch-alone : ∀ p s c i r t → decideLaunch p s c false i r t ≡ launch → i ≡ true
launch-alone true false false true _ _ refl = refl
launch-alone false _ _ _ _ _ ()
launch-alone true true _ _ _ _ ()
launch-alone true false true _ _ _ ()
launch-alone true false false false true _ ()
launch-alone true false false false false _ ()

-- The serving process is told to exit once for a request, and never where
-- processes may overlap.
retire-once : ∀ p s c o i r t → decideLaunch p s c o i r t ≡ retire → (o ≡ false) × (r ≡ false)
retire-once true false false false false false _ refl = refl , refl
retire-once false _ _ _ _ _ _ ()
retire-once true true _ _ _ _ _ ()
retire-once true false true _ _ _ _ ()
retire-once true false false _ true _ _ ()
retire-once true false false true false _ true ()
retire-once true false false true false _ false ()
retire-once true false false false false true _ ()

-- The process that is starting -----------------------------------------------------

data Progress : Set where
  -- It is ready: the request succeeded, and older processes are told to exit.
  started : Progress
  -- It took too long: it is stopped, and the request fails.
  abandon : Progress
  wait : Progress

decideProgress : (ready abandoned overdue : Bool) → Progress
decideProgress true _ _ = started
decideProgress false false true = abandon
decideProgress false true true = wait
decideProgress false _ false = wait

-- Only a process that is not yet abandoned is: the runner records it then,
-- so each is abandoned once.
abandon-fresh : ∀ s a o → decideProgress s a o ≡ abandon → a ≡ false
abandon-fresh false false true refl = refl
abandon-fresh true _ _ ()
abandon-fresh false true true ()
abandon-fresh false false false ()
abandon-fresh false true false ()

-- A process that exited ----------------------------------------------------------

data Role : Set where
  -- The one that was starting and was stopped for taking too long.
  abandoned : Role
  -- The one that is starting.
  starting : Role
  -- The newest that started, which serves.
  newest : Role
  -- An older one, which drains.
  older : Role

data Exit : Set where
  -- No process is left: the service fails, and its manager starts it afresh.
  failService : Exit
  -- The request fails, while the previous process serves.
  refuse : Exit
  -- The serving process ended, so the service does, successfully or not.
  stopService : (success : Bool) → Exit
  -- A draining process failed.
  report : Exit
  ignore : Exit

-- `alone`: no other process runs. `ok`: it exited with status 0. `retiring`:
-- it was told to exit for a request, whose process starts next.
decideExit : Role → (alone ok retiring : Bool) → Exit
decideExit abandoned true _ _ = failService
decideExit abandoned false _ _ = ignore
decideExit starting true _ _ = failService
decideExit starting false _ _ = refuse
decideExit newest _ _ true = ignore
decideExit newest alone ok false = stopService (ok && alone)
decideExit older _ false _ = report
decideExit older _ true _ = ignore

-- A request fails, with the service going on, only while another process
-- runs.
refuse-served : ∀ r a o t → decideExit r a o t ≡ refuse → a ≡ false
refuse-served starting false _ _ refl = refl
refuse-served abandoned true _ _ ()
refuse-served abandoned false _ _ ()
refuse-served starting true _ _ ()
refuse-served newest _ _ true ()
refuse-served newest _ _ false ()
refuse-served older _ false _ ()
refuse-served older _ true _ ()

-- The service ends successfully only when the process that served exited
-- successfully as the last one, untold.
data Serving : Role → Set where
  serving : Serving newest

success-last : ∀ r a o t → decideExit r a o t ≡ stopService true → Serving r × (a ≡ true) × (o ≡ true) × (t ≡ false)
success-last newest true true false refl = serving , refl , refl , refl
success-last newest true false false ()
success-last newest false true false ()
success-last newest false false false ()
success-last newest _ _ true ()
success-last abandoned true _ _ ()
success-last abandoned false _ _ ()
success-last starting true _ _ ()
success-last starting false _ _ ()
success-last older _ false _ ()
success-last older _ true _ ()
