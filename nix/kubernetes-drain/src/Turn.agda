{-# OPTIONS --erasure #-}

-- Which request of a worker may move the cluster's maintenance turn from one
-- state to another. The controller asks before every write of the turn on a
-- worker's behalf, and the write fails if the lock has changed since.
module Turn where

{-# FOREIGN GHC import qualified Lock #-}
{-# FOREIGN GHC import qualified Protocol #-}

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; _<_)

data Action : Set where
  admit certify probe resolve begin step withdraw confirm restore undo finish cancel retire park reclaim : Action
{-# COMPILE GHC Action = data Protocol.Action (Protocol.Admit | Protocol.Certify | Protocol.Probe | Protocol.Resolve | Protocol.Begin | Protocol.Step | Protocol.Withdraw | Protocol.Confirm | Protocol.Restore | Protocol.Undo | Protocol.Finish | Protocol.Cancel | Protocol.Retire | Protocol.Park | Protocol.Reclaim) #-}

-- posting: an eviction is recorded, and its answer is not known.
-- pending: the evicted Pod still ends, or its successor starts.
-- sealed: the workers have stopped.
data State : Set where
  vacant cordoning available posting pending sealed restoring releasing : State
{-# COMPILE GHC State = data Lock.State (Lock.Vacant | Lock.Cordoning | Lock.Available | Lock.Posting | Lock.Pending | Lock.Sealed | Lock.Restoring | Lock.Releasing) #-}

private
  drains settles ends : Action → Bool

  drains step = true
  drains withdraw = true
  drains undo = true
  drains _ = false

  settles cancel = true
  settles a = drains a

  ends resolve = true
  ends restore = true
  ends undo = true
  ends finish = true
  ends cancel = true
  ends _ = false

moves : State → State → Action → Bool
moves vacant cordoning begin = true
moves vacant sealed probe = true
moves vacant sealed reclaim = true
moves cordoning available begin = true
moves cordoning available resolve = true
moves cordoning available cancel = true
moves available available a = settles a
moves available posting a = drains a
moves available sealed confirm = true
moves available restoring cancel = true
moves available releasing finish = true
moves available releasing cancel = true
moves available vacant retire = true
moves posting available a = settles a
moves posting pending a = settles a
moves pending available a = settles a
moves sealed sealed confirm = true
moves sealed restoring restore = true
moves sealed releasing finish = true
moves sealed vacant park = true
moves restoring restoring restore = true
moves restoring restoring cancel = true
moves restoring available undo = true
moves restoring releasing finish = true
moves restoring releasing cancel = true
moves releasing releasing finish = true
moves releasing vacant a = ends a
moves _ _ _ = false

-- own: the turn belongs to the asking workers, or nobody holds it.
write : (own : Bool) → State → State → Action → Bool
write true = moves
write false _ _ _ = false
{-# COMPILE GHC write as write #-}

private
  @0 foreign-turn : ∀ s t a → write false s t a ≡ false
  foreign-turn _ _ _ = refl

  -- One holder at a time: a turn begins only while nobody holds one.
  @0 exclusive : ∀ s a → write true s cordoning a ≡ true → s ≡ vacant
  exclusive vacant _ _ = refl
  exclusive cordoning _ ()
  exclusive available _ ()
  exclusive posting _ ()
  exclusive pending _ ()
  exclusive sealed _ ()
  exclusive restoring _ ()
  exclusive releasing _ ()

  data Evicting : State → Set where
    posting : Evicting posting
    pending : Evicting pending

  data Cancels : State → State → Set where
    stay : ∀ {s} → Cancels s s
    then : ∀ {s u} t → moves s t cancel ≡ true → Cancels t u → Cancels s u

  @0 before : ∀ s {t} → moves s t cancel ≡ true → Evicting t → Evicting s
  before posting _ pending = posting
  before vacant () posting
  before vacant () pending
  before cordoning () posting
  before cordoning () pending
  before available () posting
  before available () pending
  before posting () posting
  before pending () posting
  before pending () pending
  before sealed () posting
  before sealed () pending
  before restoring () posting
  before restoring () pending
  before releasing () posting
  before releasing () pending

  -- However often a cancel repeats, an eviction that is outstanding then was
  -- outstanding before it.
  @0 cancelled : ∀ {s t} → Cancels s t → Evicting t → Evicting s
  cancelled stay e = e
  cancelled (then _ m rest) e = before _ m (cancelled rest e)

  -- An outstanding eviction neither frees the turn nor stops a worker.
  @0 kept : ∀ {s} → Evicting s → ∀ a → write true s vacant a ≡ false
  kept posting _ = refl
  kept pending _ = refl

  @0 unreleased : ∀ {s} → Evicting s → ∀ a → write true s releasing a ≡ false
  unreleased posting _ = refl
  unreleased pending _ = refl

  @0 running : ∀ {s} → Evicting s → ∀ a → write true s sealed a ≡ false
  running posting _ = refl
  running pending _ = refl

  -- Only stopped workers leave their turn to others, and they get it back as
  -- stopped workers.
  @0 parked : ∀ s → write true s vacant park ≡ true → s ≡ sealed
  parked sealed _ = refl
  parked vacant ()
  parked cordoning ()
  parked available ()
  parked posting ()
  parked pending ()
  parked restoring ()
  parked releasing ()

  @0 reclaimed : ∀ t → write true vacant t reclaim ≡ true → t ≡ sealed
  reclaimed sealed _ = refl
  reclaimed vacant ()
  reclaimed cordoning ()
  reclaimed available ()
  reclaimed posting ()
  reclaimed pending ()
  reclaimed restoring ()
  reclaimed releasing ()

  -- From every state, the holder's requests can lead to a free turn.
  data Frees : State → Set where
    free : Frees vacant
    by : ∀ {s} t a → write true s t a ≡ true → Frees t → Frees s

  @0 terminable : ∀ s → Frees s
  terminable vacant = free
  terminable cordoning = by available cancel refl (by releasing cancel refl (by vacant cancel refl free))
  terminable available = by releasing cancel refl (by vacant cancel refl free)
  terminable posting = by available cancel refl (by releasing cancel refl (by vacant cancel refl free))
  terminable pending = by available cancel refl (by releasing cancel refl (by vacant cancel refl free))
  terminable sealed = by releasing finish refl (by vacant finish refl free)
  terminable restoring = by releasing finish refl (by vacant finish refl free)
  terminable releasing = by vacant finish refl free

-- Drains reserve replacement capacity until their workers have stopped.
-- While maintenance overlaps, one turn at most can move applications.
availableSlot : (limit used : Nat) (separate stopped : Bool) → Bool
availableSlot limit used true true = used < limit
availableSlot _ _ _ _ = false
{-# COMPILE GHC availableSlot as availableSlot #-}

data @0 Room (limit used : Nat) : Bool → Bool → Set where
  enough : (used < limit) ≡ true → Room limit used true true

@0 no-double-booking : ∀ n used separate stopped →
  availableSlot n used separate stopped ≡ true → Room n used separate stopped
no-double-booking _ _ true true p = enough p
