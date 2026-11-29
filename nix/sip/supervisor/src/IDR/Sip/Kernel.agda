{-# OPTIONS --safe --erasure #-}

-- Decisions of a SIP gateway's supervisor about its Kamailio generations, from
-- facts that the Haskell side gathers.
module IDR.Sip.Kernel where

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

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

-- Kamailio's generations ---------------------------------------------------------------

-- A generation runs in a slot with its own ports. The current one takes new
-- traffic; those it replaced drain their connections, then stop; one that
-- stops frees its slot once it has exited.

data Slotting : Set where
  -- A new generation starts in a free slot.
  start : Slotting
  -- Every slot is taken: the oldest draining generation stops, and the new
  -- one waits for its slot.
  stopOldest : Slotting
  -- The new one waits: for a slot of a generation that stops, or while none
  -- drains.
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

-- A draining generation is cut short only for a wanted one that has no slot,
-- and one at a time: never while another stops.
stop-needed : ∀ r f s d → decideSlot r f s d ≡ stopOldest → (r ≡ true) × (f ≡ false) × (s ≡ false) × (d ≡ true)
stop-needed true false false true refl = refl , refl , refl , refl
stop-needed false _ _ _ ()
stop-needed true true _ _ ()
stop-needed true false true _ ()
stop-needed true false false false ()

-- Whether a draining generation has drained: it has no public connections
-- and no transactions, not before its transactions of the switch end, or it
-- has drained for the gateway's limit.
drained : (settled quiet still limit : Bool) → Bool
drained settled quiet still limit = (settled && quiet && still) || limit

-- Without a limit, a generation that still has connections or transactions,
-- or whose switch has not settled, goes on.
drained-sound : ∀ s q i → drained s q i false ≡ true → (s ≡ true) × (q ≡ true) × (i ≡ true)
drained-sound true true true refl = refl , refl , refl
drained-sound true true false ()
drained-sound true false _ ()
drained-sound false _ _ ()
