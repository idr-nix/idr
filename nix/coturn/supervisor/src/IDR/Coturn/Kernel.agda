{-# OPTIONS --safe --erasure #-}

-- Decisions of a coturn gateway's supervisor about its generations, from facts
-- that the Haskell side gathers.
module IDR.Coturn.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

infixr 6 _&&_
_&&_ : Bool → Bool → Bool
true && b = b
false && _ = false

infixr 5 _||_
_||_ : Bool → Bool → Bool
true || _ = true
false || b = b

not : Bool → Bool
not true = false
not false = true

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

infixr 1 _⊎_
data _⊎_ (A B : Set) : Set where
  left : A → A ⊎ B
  right : B → A ⊎ B

-- Slots ----------------------------------------------------------------------

-- A generation runs in a slot with its own ports. The current one takes new
-- traffic; those that it replaced keep their allocations, then stop; one
-- that stops frees its slot once it has exited.

data Slotting : Set where
  -- A new generation starts in a free slot.
  start : Slotting
  -- Every slot is taken: the oldest generation that drains stops, and the
  -- new one waits for its slot.
  stopOldest : Slotting
  -- The new one waits: for the slot of a generation that stops.
  hold : Slotting
  -- No new generation is wanted.
  idle : Slotting

-- `replace`: the current generation is to be replaced. `free`: a slot is
-- free. `stopping`: a generation stops. `draining`: one drains.
decideSlot : (replace free stopping draining : Bool) → Slotting
decideSlot false _ _ _ = idle
decideSlot true true _ _ = start
decideSlot true false true _ = hold
decideSlot true false false true = stopOldest
decideSlot true false false false = hold

-- A generation starts only when wanted and in a free slot.
start-free : ∀ r f s d → decideSlot r f s d ≡ start → (r ≡ true) × (f ≡ true)
start-free true true _ _ refl = refl , refl
start-free false _ _ _ ()
start-free true false true _ ()
start-free true false false true ()
start-free true false false false ()

-- A generation that drains is cut short only for a wanted one that has no
-- slot, and one at a time: never while another stops.
stop-needed : ∀ r f s d → decideSlot r f s d ≡ stopOldest → (r ≡ true) × (f ≡ false) × (s ≡ false) × (d ≡ true)
stop-needed true false false true refl = refl , refl , refl , refl
stop-needed false _ _ _ ()
stop-needed true true _ _ ()
stop-needed true false true _ ()
stop-needed true false false false ()

-- Nothing stops while no new generation is wanted.
idle-unwanted : ∀ f s d → decideSlot false f s d ≡ idle
idle-unwanted _ _ _ = refl

-- Changes -------------------------------------------------------------------

-- What a change does to the running generations: `generation`, a new
-- configuration, which a new generation starts with; `files`, files that
-- generations read again on SIGUSR2, as certificates; `database`, the user
-- database, which every generation reads as it goes.
record Actions : Set where
  constructor actions
  field
    newGeneration : Bool
    signal : Bool
    applyDatabase : Bool

open Actions public

decideChange : (generation files database : Bool) → Actions
decideChange generation files database = actions generation files database

-- Files and the database never start a generation: their allocations stay
-- where they are.
files-in-place : ∀ f d → newGeneration (decideChange false f d) ≡ false
files-in-place _ _ = refl

-- A new configuration always starts one: a running generation never
-- serves a configuration other than its own.
configuration-new : ∀ f d → newGeneration (decideChange true f d) ≡ true
configuration-new _ _ = refl

-- Renewed files reach every running generation, also those that drain,
-- which the new one does not replace in this.
files-everywhere : ∀ g d → signal (decideChange g true d) ≡ true
files-everywhere _ _ = refl

-- Draining ------------------------------------------------------------------

-- Whether a generation that drains stops: the switch sends new traffic
-- elsewhere and two looks a few seconds apart found no allocation, or it has
-- drained for the gateway's limit.
drained : (settled empty limit : Bool) → Bool
drained settled empty limit = (settled && empty) || limit

-- Without a limit, a generation that has allocations, or that new traffic
-- may still reach, goes on.
drained-sound : ∀ s e → drained s e false ≡ true → (s ≡ true) × (e ≡ true)
drained-sound true true refl = refl , refl
drained-sound true false ()
drained-sound false _ ()

-- Retries -------------------------------------------------------------------

-- Whether a configuration with which a generation did not start is tried
-- again: when a reload asks for it, when it is another one, or after a
-- while.
retry : (asked changed elapsed : Bool) → Bool
retry asked changed elapsed = asked || changed || elapsed

-- A configuration that failed is not started again over and over: only an
-- explicit request, a change or time lets it.
retry-bounded : ∀ a c e → retry a c e ≡ true → (a ≡ true) ⊎ ((c ≡ true) ⊎ (e ≡ true))
retry-bounded true _ _ refl = left refl
retry-bounded false true _ refl = right (left refl)
retry-bounded false false true refl = right (right refl)
retry-bounded false false false ()
