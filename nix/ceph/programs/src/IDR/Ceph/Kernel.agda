{-# OPTIONS --safe --erasure #-}

-- Decisions about a Ceph cluster, from facts that the Haskell side gathers:
-- what to do with a resource of the cluster that is or is not declared, when
-- a monitor may leave, and what to do with an OSD's device.
module IDR.Ceph.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _<_)

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

data ⊥ : Set where

infixr 1 _⊎_
data _⊎_ (A B : Set) : Set where
  left : A → A ⊎ B
  right : B → A ⊎ B

-- Resources ----------------------------------------------------------------------

-- What happens to a resource that the cluster has and the configuration no
-- longer declares. One that only grants or configures goes. One that serves
-- data closes: it keeps the data and serves it to nobody. One that is data
-- stays as it is.
data Class : Set where
  removable closable kept : Class

-- `remove` and `close` exist only for the classes that allow them: no
-- decision removes a resource that holds data.
data Action : Class → Set where
  none : ∀ {c} → Action c
  -- The cluster has no such resource yet.
  create : ∀ {c} → Action c
  -- The resource differs from its declaration.
  update : ∀ {c} → Action c
  remove : Action removable
  close : Action closable

-- What the configuration no longer declares. `settled`: a closable resource
-- is closed already.
retire : (c : Class) (settled : Bool) → Action c
retire removable _ = remove
retire closable false = close
retire closable true = none
retire kept _ = none

-- `declared`: the configuration has the resource. `present`: the cluster
-- has it. `settled`: it is as declared, or, undeclared, closed.
decide : (c : Class) (declared present settled : Bool) → Action c
decide _ true false _ = create
decide _ true true false = update
decide _ true true true = none
decide _ false false _ = none
decide c false true settled = retire c settled

-- A resource that is as declared is left alone: applying twice does nothing
-- the second time.
settled-none : ∀ c → decide c true true true ≡ none
settled-none _ = refl

-- What is no longer declared loses its access: a removable resource goes,
-- and a closable one closes unless it is closed.
undeclared-removed : ∀ s → decide removable false true s ≡ remove
undeclared-removed _ = refl

undeclared-closed : decide closable false true false ≡ close
undeclared-closed = refl

-- What is declared is never removed or closed.
declared-stays : ∀ p s → decide removable true p s ≡ remove → ⊥
declared-stays false _ ()
declared-stays true false ()
declared-stays true true ()

declared-open : ∀ p s → decide closable true p s ≡ close → ⊥
declared-open false _ ()
declared-open true false ()
declared-open true true ()

-- Nothing is removed or closed that the cluster does not have.
absent-none : ∀ c s → decide c false false s ≡ none
absent-none _ _ = refl

-- Monitors -----------------------------------------------------------------------

-- A monitor that is no longer declared leaves the monitor map only if the
-- monitors that then remain in quorum are still more than half of the map,
-- so that the cluster keeps its quorum. `quorum`: the monitors in quorum.
-- `members`: those in the map, the leaving one too. `voting`: the leaving
-- one is in quorum.
remaining : (quorum : Nat) (voting : Bool) → Nat
remaining q false = q
remaining zero true = zero
remaining (suc q) true = q

mayLeave : (quorum members : Nat) (voting : Bool) → Bool
mayLeave _ zero _ = false
mayLeave q (suc rest) voting = rest < remaining q voting + remaining q voting

-- No monitor leaves while none votes.
none-voting : ∀ m v → mayLeave zero m v ≡ false
none-voting zero _ = refl
none-voting (suc _) false = refl
none-voting (suc _) true = refl

-- The only monitor of a map never leaves it. The quorum is within the map.
last-stays : ∀ q → (q < suc (suc zero)) ≡ true → mayLeave q (suc zero) true ≡ false
last-stays zero _ = refl
last-stays (suc zero) _ = refl
last-stays (suc (suc _)) ()

-- Of two monitors, one that votes leaves only while both vote: the other
-- then is the whole quorum of the map that remains.
pair-stays : ∀ q → (q < suc (suc (suc zero))) ≡ true → mayLeave q (suc (suc zero)) true ≡ true → q ≡ suc (suc zero)
pair-stays zero _ ()
pair-stays (suc zero) _ ()
pair-stays (suc (suc zero)) _ _ = refl
pair-stays (suc (suc (suc _))) ()

-- A monitor that still votes stays in the map until it has stopped: removed
-- while it runs, as on a machine that has not taken the deployment yet, it
-- would join again. But for a map of two: once one of them stops, the other
-- has no quorum to remove it with, so it leaves while both vote.
leaves : (quorum members : Nat) (voting : Bool) → Bool
leaves q m false = mayLeave q m false
leaves q (suc (suc zero)) true = mayLeave q (suc (suc zero)) true
leaves _ zero true = false
leaves _ (suc zero) true = false
leaves _ (suc (suc (suc _))) true = false

-- Whichever monitor leaves, a majority of the map stays behind.
leaves-safe : ∀ q m v → leaves q m v ≡ true → mayLeave q m v ≡ true
leaves-safe _ _ false proof = proof
leaves-safe _ (suc (suc zero)) true proof = proof
leaves-safe _ zero true ()
leaves-safe _ (suc zero) true ()
leaves-safe _ (suc (suc (suc _))) true ()

-- A control instance with no assignment may claim an ID only for a
-- fresh store. A reservation survives failure, regardless of liveness.
mayReserve : (hasStore reserved : Bool) → Bool
mayReserve false false = true
mayReserve _ _ = false

reserve-fresh : ∀ s r → mayReserve s r ≡ true → (s ≡ false) × (r ≡ false)
reserve-fresh false false refl = refl , refl
reserve-fresh false true ()
reserve-fresh true _ ()

-- OSD devices --------------------------------------------------------------------

-- What a device's BlueStore label says.
data Label : Set where
  -- The device has no label.
  unlabelled : Label
  -- This OSD's, made whole.
  own : Label
  -- This OSD's, of a making that did not finish: the OSD never ran.
  unfinished : Label
  -- Another OSD's.
  foreign : Label

data Device : Set where
  -- A new OSD is made on the device.
  format : Device
  -- The device holds this OSD.
  adopt : Device
  -- The device holds something else: the OSD does not start.
  refuse : Device

-- `blank`: the device has no signature of a filesystem, a partition table or
-- other known data.
decideDevice : Label → (blank : Bool) → Device
decideDevice own _ = adopt
decideDevice unfinished _ = format
decideDevice foreign _ = refuse
decideDevice unlabelled true = format
decideDevice unlabelled false = refuse

-- Only a device that holds nothing is formatted: one without a label and
-- without a signature, or one that this OSD began to be made on.
format-blank : ∀ l b → decideDevice l b ≡ format → ((l ≡ unlabelled) × (b ≡ true)) ⊎ (l ≡ unfinished)
format-blank unlabelled true refl = left (refl , refl)
format-blank unfinished _ refl = right refl
format-blank unlabelled false ()
format-blank own _ ()
format-blank foreign _ ()

-- A device that holds this OSD is never formatted again.
own-kept : ∀ b → decideDevice own b ≡ adopt
own-kept _ = refl

-- After a dynamic slot has been commissioned, a missing label may
-- mean the wrong device was attached. Never make a replacement on boot.
commission : Bool → Device → Device
commission true format = refuse
commission _ d = d

commissioned-never-formats : ∀ d → commission true d ≡ format → ⊥
commissioned-never-formats format ()
commissioned-never-formats adopt ()
commissioned-never-formats refuse ()

-- The cluster's lock --------------------------------------------------------------

-- One machine at a time restarts a daemon. The lock is a value that the
-- machines share, with its holder and the time until which it holds.
data Lock : Set where
  -- The machine proposes itself as the holder.
  take : Lock
  -- The machine holds the lock.
  held : Lock
  -- Another machine holds it.
  wait : Lock

-- `present`: the lock has a holder. `mine`: this machine. `expired`: its
-- time has passed.
decideLock : (present mine expired : Bool) → Lock
decideLock false _ _ = take
decideLock true true false = held
decideLock true true true = take
decideLock true false true = take
decideLock true false false = wait

-- A machine takes the lock from another only after its time.
take-expired : ∀ e → decideLock true false e ≡ take → e ≡ true
take-expired true refl = refl
take-expired false ()

-- A machine counts on the lock only while it is the holder, within its time.
held-mine : ∀ p m e → decideLock p m e ≡ held → (p ≡ true) × (m ≡ true) × (e ≡ false)
held-mine true true false refl = refl , refl , refl
held-mine false _ _ ()
held-mine true true true ()
held-mine true false true ()
held-mine true false false ()
