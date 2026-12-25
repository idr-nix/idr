{-# OPTIONS --erasure #-}

-- The arithmetic that memory safety and the queue's bound depend on.
module IDR.Connectivity.Datagram.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _-_; _<_)

private
  data _≤_ : Nat → Nat → Set where
    z≤ : ∀ {n} → zero ≤ n
    s≤ : ∀ {m n} → m ≤ n → suc m ≤ suc n

  @0 below : ∀ m n → (m < suc n) ≡ true → m ≤ n
  below zero _ _ = z≤
  below (suc _) zero ()
  below (suc m) (suc n) ok = s≤ (below m n ok)

  @0 above : ∀ {m n} → m ≤ n → (m < suc n) ≡ true
  above z≤ = refl
  above (s≤ le) = above le

  @0 reflexive : ∀ n → n ≤ n
  reflexive zero = z≤
  reflexive (suc n) = s≤ (reflexive n)

  @0 transitive : ∀ {a b c} → a ≤ b → b ≤ c → a ≤ c
  transitive z≤ _ = z≤
  transitive (s≤ p) (s≤ q) = s≤ (transitive p q)

  @0 extend : ∀ m n → m ≤ (m + n)
  extend zero _ = z≤
  extend (suc m) n = s≤ (extend m n)

  @0 weaken : ∀ {a b} → a ≤ b → a ≤ suc b
  weaken z≤ = z≤
  weaken (s≤ p) = s≤ (weaken p)

  @0 shift : ∀ n {c d} → c ≤ d → c ≤ (n + d)
  shift zero q = q
  shift (suc n) q = weaken (shift n q)

  @0 add : ∀ {a b c d} → a ≤ b → c ≤ d → (a + c) ≤ (b + d)
  add {b = b} z≤ q = shift b q
  add (s≤ p) q = s≤ (add p q)

  @0 restore : ∀ {m n} → m ≤ n → m + (n - m) ≡ n
  restore z≤ = refl
  restore (s≤ le) rewrite restore le = refl


-- What is left of `length` after `taken`.
remaining : (taken length : Nat) → Maybe Nat
remaining taken length with taken < suc length
... | true = just (length - taken)
... | false = nothing
{-# COMPILE GHC remaining as remaining #-}

-- Reading or writing `taken` and then the rest stays within the buffer.
@0 remaining-exact : ∀ taken length {rest} → remaining taken length ≡ just rest → taken + rest ≡ length
remaining-exact taken length eq with taken < suc length in fits
remaining-exact taken length refl | true = restore (below taken length fits)
remaining-exact taken length () | false

-- Whether a packet of `size` may wait. `flow` is part of `peer`, which is part
-- of `used`: each may only grow into what the others leave free.
admit : (capacity used peer flow size : Nat) → Bool
admit capacity used peer flow size = ((size + used) + (peer + flow)) < suc capacity
{-# COMPILE GHC admit as admit #-}

@0 bounded : ∀ capacity used peer flow size →
  admit capacity used peer flow size ≡ true → (size + used) ≤ capacity
bounded capacity used peer flow size ok =
  transitive (extend (size + used) (peer + flow)) (below _ capacity ok)

-- However much one flow sends, it leaves two thirds to the others.
@0 shared : ∀ capacity used peer flow size → flow ≤ peer → peer ≤ used →
  admit capacity used peer flow size ≡ true → ((size + flow) + (flow + flow)) ≤ capacity
shared capacity used peer flow size inPeer inUsed ok =
  transitive
    (add (add (reflexive size) (transitive inPeer inUsed)) (add inPeer (reflexive flow)))
    (below _ capacity ok)

-- Nothing but a full queue refuses the first packet to a peer.
@0 quiet : ∀ capacity used size → ((size + used) + zero) ≤ capacity →
  admit capacity used zero zero size ≡ true
quiet _ _ _ fits = above fits
