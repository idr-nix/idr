{-# OPTIONS --safe --erasure #-}

module Enrollment where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.List
open import Agda.Builtin.Maybe

-- Fold the mesh members, remembering whether a match has already been
-- found. A result of `nothing` rejects even a partial match.
member : (found name address : Bool) → Maybe Bool
member found false false = just found
member false true true = just true
member _ _ _ = nothing

record Peer : Set where
  constructor peer
  field name address : Bool

scan : Bool → List Peer → Bool
scan found [] = found
scan found (peer n a ∷ ps) with member found n a
... | nothing = false
... | just next = scan next ps

-- An accepted suffix contains exactly the missing match, and every other
-- peer in it differs in both name and address.
data @0 Matches : Bool → List Peer → Set where
  done : Matches true []
  skip : ∀ {found ps} → Matches found ps → Matches found (peer false false ∷ ps)
  unique : ∀ {ps} → Matches true ps → Matches false (peer true true ∷ ps)

@0 exact : ∀ found ps → scan found ps ≡ true → Matches found ps
exact true [] _ = done
exact found (peer false false ∷ ps) yes = skip (exact found ps yes)
exact false (peer true true ∷ ps) yes = unique (exact true ps yes)
exact false (peer false true ∷ ps) ()
exact true (peer false true ∷ ps) ()

-- A worker listed for ordinary retirement must still be able to drain.
-- A revoked worker, or one whose retirement committed, cannot renew.
reserve : (fresh sameKey bound closed retiring revoked : Bool) → Bool
reserve true  false false false false false = true
reserve false true  true  _     _     false = true
reserve false true  false false _     false = true
reserve _     _     _     _     _     _     = false

@0 pinned : ∀ b c t r → reserve false false b c t r ≡ false
pinned _ _ _ _ = refl

-- For a single name the API serializes successful writes. Create requires
-- absence, updates require the revision read, and retirement keeps the
-- record. Include both retries and requests to a different registrar.
module _ {Key : Set} (equal : Key → Key → Bool)
         (@0 sound : ∀ x y → equal x y ≡ true → x ≡ y) where

  data @0 History (owner : Key) : Key → Set where
    create : History owner owner
    accept : ∀ {old key b c t r} → History owner old →
             reserve false (equal old key) b c t r ≡ true → History owner key

  @0 one-owner : ∀ {owner key} → History owner key → owner ≡ key
  one-owner create = refl
  one-owner (accept {old} {key} history yes) with equal old key in eq | yes
  ... | false | ()
  ... | true | _ rewrite one-owner history = sound old key eq

@0 closed-pool : ∀ f k t r → reserve f k false true t r ≡ false
closed-pool false false _ _ = refl
closed-pool false true  _ _ = refl
closed-pool true false _ _ = refl
closed-pool true true  _ _ = refl

@0 revoked : ∀ f k b c t → reserve f k b c t true ≡ false
revoked false false _ _ _ = refl
revoked false true true _ _ = refl
revoked false true false false _ = refl
revoked false true false true _ = refl
revoked true true _ _ _ = refl
revoked true false true _ _ = refl
revoked true false false true _ = refl
revoked true false false false true = refl
revoked true false false false false = refl

@0 draining : ∀ closed → reserve false true true closed true false ≡ true
draining _ = refl

-- An old Lease after an API outage is insufficient. Watch a complete
-- renewal interval too. Only a drained worker can skip the extra hour.
retire : (revoked' present stable expired marked hour : Bool) → Bool
retire true  _     _    _    _    _    = true
retire false false _    _    _    _    = true
retire false true  true true true _    = true
retire false true  true true _    true = true
retire _     _     _    _    _    _    = false

data @0 Idle : Bool → Bool → Bool → Bool → Set where
  drained : ∀ {hour} → Idle true true true hour
  offline : Idle true true false true

@0 retirement-safe : ∀ s e m h → retire false true s e m h ≡ true → Idle s e m h
retirement-safe true true true _ _ = drained
retirement-safe true true false true _ = offline

@0 cutoff : ∀ p s e m h → retire true p s e m h ≡ true
cutoff _ _ _ _ _ = refl
