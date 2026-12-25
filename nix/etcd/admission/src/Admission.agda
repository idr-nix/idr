{-# OPTIONS --erasure #-}

-- Which registrations install a peer, and how long a peer stays.
module Admission where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.Maybe
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _<_)

{-# FOREIGN GHC import qualified Step #-}

data Step : Set where
  add keep renew full collision superseded : Step
{-# COMPILE GHC Step = data Step.Step (Step.Add | Step.Keep | Step.Renew | Step.Full | Step.Collision | Step.Superseded) #-}

-- An installed peer is known by whether it holds the group's current key.
-- The proof shows whether its sender does. A replayed proof of the previous
-- key must not take the current one from a peer.
decide : (known : Maybe Bool) (current taken : Bool) (count limit : Nat) → Step
decide (just true) true _ _ _ = keep
decide (just true) false _ _ _ = superseded
decide (just false) true _ _ _ = renew
decide (just false) false _ _ _ = keep
decide nothing _ true _ _ = collision
decide nothing _ false count limit with count < limit
... | true = add
... | false = full
{-# COMPILE GHC decide as decide #-}

-- Monotonic milliseconds. A peer without a handshake has the grace period.
retain : (now since : Nat) (confirmed : Bool) (grace idle : Nat) → Bool
retain now since true grace idle = now < (since + idle)
retain now since false grace idle = now < (since + grace)
{-# COMPILE GHC retain as retain #-}

fresh : (now issued lifetime : Nat) → Bool
fresh now issued lifetime with now < issued
... | true = false
... | false = now < (issued + lifetime)
{-# COMPILE GHC fresh as fresh #-}

after : Step → Nat → Nat
after add count = suc count
after _ count = count

bounded : ∀ known current taken count limit →
  (count < suc limit) ≡ true →
  (after (decide known current taken count limit) count < suc limit) ≡ true
bounded (just true) true _ _ _ within = within
bounded (just true) false _ _ _ within = within
bounded (just false) true _ _ _ within = within
bounded (just false) false _ _ _ within = within
bounded nothing _ true _ _ within = within
bounded nothing _ false count limit within with count < limit in room
... | true = room
... | false = within

-- A lowered limit leaves a group above it, which then takes no more peers.
data Admitted : Maybe Bool → Bool → Nat → Nat → Set where
  new : ∀ {count limit} → (count < limit) ≡ true → Admitted nothing false count limit

adds : ∀ known current taken count limit →
  decide known current taken count limit ≡ add → Admitted known taken count limit
adds (just true) true _ _ _ ()
adds (just true) false _ _ _ ()
adds (just false) true _ _ _ ()
adds (just false) false _ _ _ ()
adds nothing _ true _ _ ()
adds nothing _ false count limit added with count < limit in room
... | true = new room
adds nothing _ false count limit () | false

renews : ∀ known current taken count limit →
  decide known current taken count limit ≡ renew → current ≡ true
renews _ true _ _ _ _ = refl
renews (just true) false _ _ _ ()
renews (just false) false _ _ _ ()
renews nothing false true _ _ ()
renews nothing false false count limit renewed with count < limit
renews nothing false false count limit () | true
renews nothing false false count limit () | false

data _≤_ : Nat → Nat → Set where
  z≤n : ∀ {n} → zero ≤ n
  s≤s : ∀ {m n} → m ≤ n → suc m ≤ suc n

private
  later : ∀ {m n} → m ≤ n → m ≤ suc n
  later z≤n = z≤n
  later (s≤s less) = s≤s (later less)

  above : ∀ {m n} k → m ≤ n → m ≤ (k + n)
  above zero less = less
  above (suc k) less = later (above k less)

  sums : ∀ {a b m n} → a ≤ b → m ≤ n → (a + m) ≤ (b + n)
  sums {b = b} z≤n more = above b more
  sums (s≤s less) more = s≤s (sums less more)

  extends : ∀ n {a b} → a ≤ b → (n < a) ≡ true → (n < b) ≡ true
  extends zero (s≤s _) _ = refl
  extends (suc n) (s≤s less) before = extends n less before

-- While a proof can be replayed, the peer it installed is still there. So a
-- replay never brings an expired peer back.
replay : ∀ now issued since confirmed lifetime grace idle →
  issued ≤ since → lifetime ≤ grace → lifetime ≤ idle →
  fresh now issued lifetime ≡ true → retain now since confirmed grace idle ≡ true
replay now issued since confirmed lifetime grace idle ordered graced idled valid with now < issued
replay now issued since true lifetime grace idle ordered graced idled valid | false = extends now (sums ordered idled) valid
replay now issued since false lifetime grace idle ordered graced idled valid | false = extends now (sums ordered graced) valid
