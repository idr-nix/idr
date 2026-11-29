{-# OPTIONS --safe --erasure #-}

-- What the supervisor does with a request to run a configuration, with an
-- Envoy that is starting, and with one that exited, from facts that the
-- Haskell side gathers. A new Envoy takes over from the one that serves, which
-- drains and exits. One that fails while it starts leaves Envoy's shared
-- state as it is, which every later Envoy would wait for: the supervisor is
-- then stuck, and starts no other.
module IDR.Envoy.Supervisor.Kernel where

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
  -- No request waits, or an Envoy is starting: one starts at a time.
  nothing : Launch
  -- The newest Envoy that started runs the request's configuration.
  served : Launch
  -- Stuck: the request fails with the reason.
  refused : Launch
  launch : Launch
  -- The previous Envoy settles first.
  later : Launch

decideLaunch : (pending starting same stuck settled : Bool) → Launch
decideLaunch false _ _ _ _ = nothing
decideLaunch true true _ _ _ = nothing
decideLaunch true false true _ _ = served
decideLaunch true false false true _ = refused
decideLaunch true false false false true = launch
decideLaunch true false false false false = later

-- An Envoy starts only for a request, while none is starting, and never once
-- the supervisor is stuck.
launch-sound : ∀ p s c k t → decideLaunch p s c k t ≡ launch → (p ≡ true) × (s ≡ false) × (k ≡ false)
launch-sound true false false false true refl = refl , refl , refl
launch-sound false _ _ _ _ ()
launch-sound true true _ _ _ ()
launch-sound true false true _ _ ()
launch-sound true false false true _ ()
launch-sound true false false false false ()

-- The Envoy that is starting -------------------------------------------------------

data Progress : Set where
  -- It serves the admin interface: the request succeeded.
  started : Progress
  -- It took too long: it is stopped, and the supervisor is stuck.
  abandon : Progress
  wait : Progress

decideProgress : (serves abandoned overdue : Bool) → Progress
decideProgress true _ _ = started
decideProgress false false true = abandon
decideProgress false true true = wait
decideProgress false _ false = wait

-- Only an Envoy that is not yet abandoned is: the runner records it then,
-- so each is abandoned once.
abandon-fresh : ∀ s a o → decideProgress s a o ≡ abandon → a ≡ false
abandon-fresh false false true refl = refl
abandon-fresh true _ _ ()
abandon-fresh false true true ()
abandon-fresh false false false ()
abandon-fresh false true false ()

-- An Envoy that exited -----------------------------------------------------------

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
  -- The abandoned epoch had no successor, so the next takes its number.
  reuse : Exit
  -- No Envoy is left: the service fails, and its manager starts it afresh.
  failService : Exit
  -- Envoy refuses to start while the previous one is still initializing: the
  -- same request and epoch again.
  retry : Exit
  -- The request fails and the supervisor is stuck, while the previous Envoy
  -- serves.
  stick : Exit
  -- The serving Envoy ended, so the service does, successfully or not.
  stopService : (success : Bool) → Exit
  -- A draining Envoy failed.
  report : Exit
  ignore : Exit

-- `alone`: no other Envoy runs. `ok`: it exited with status 0. `early`: the
-- previous Envoy started less than five seconds ago, and the request was
-- tried fewer than ten times.
decideExit : Role → (alone ok early : Bool) → Exit
decideExit abandoned _ _ _ = reuse
decideExit starting true _ _ = failService
decideExit starting false false true = retry
decideExit starting false false false = stick
decideExit starting false true _ = stick
decideExit newest alone ok _ = stopService (ok && alone)
decideExit older _ false _ = report
decideExit older _ true _ = ignore

-- A request fails as stuck, or is tried again, only while another Envoy
-- runs: the service goes on with it.
stick-served : ∀ r a o e → decideExit r a o e ≡ stick → a ≡ false
stick-served starting false false false refl = refl
stick-served starting false true _ refl = refl
stick-served abandoned _ _ _ ()
stick-served starting true _ _ ()
stick-served starting false false true ()
stick-served newest _ _ _ ()
stick-served older _ false _ ()
stick-served older _ true _ ()

retry-served : ∀ r a o e → decideExit r a o e ≡ retry → (a ≡ false) × (o ≡ false)
retry-served starting false false true refl = refl , refl
retry-served abandoned _ _ _ ()
retry-served starting true _ _ ()
retry-served starting false false false ()
retry-served starting false true _ ()
retry-served newest _ _ _ ()
retry-served older _ false _ ()
retry-served older _ true _ ()

-- The service ends successfully only when the Envoy that served exited
-- successfully as the last one.
data Serving : Role → Set where
  serving : Serving newest

success-last : ∀ r a o e → decideExit r a o e ≡ stopService true → Serving r × (a ≡ true) × (o ≡ true)
success-last newest true true _ refl = serving , refl , refl
success-last newest true false _ ()
success-last newest false true _ ()
success-last newest false false _ ()
success-last abandoned _ _ _ ()
success-last starting true _ _ ()
success-last starting false false true ()
success-last starting false false false ()
success-last starting false true _ ()
success-last older _ false _ ()
success-last older _ true _ ()
