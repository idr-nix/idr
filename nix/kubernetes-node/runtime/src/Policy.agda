{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _<_; _==_)

data _≤_ : Nat → Nat → Set where
  z≤n : ∀ {n} → zero ≤ n
  s≤s : ∀ {m n} → m ≤ n → suc m ≤ suc n

data ⊥ : Set where

cong-suc : ∀ {m n} → m ≡ n → suc m ≡ suc n
cong-suc refl = refl

-- A reservation, counted in slots, only grows until the worker is retired.
-- A lower declaration keeps it. Shrinking is not representable.
data Change : Set where
  keep : Change
  grow : Nat → Change

change : Nat → Nat → Change
change _ zero = keep
change zero (suc r) = grow (suc r)
change (suc h) (suc r) = change h r

@0 keep-covers : ∀ h r → change h r ≡ keep → r ≤ h
keep-covers _ zero _ = z≤n
keep-covers zero (suc r) ()
keep-covers (suc h) (suc r) p = s≤s (keep-covers h r p)

@0 grow-exact : ∀ h r n → change h r ≡ grow n → h + n ≡ r
grow-exact _ zero _ ()
grow-exact zero (suc r) _ refl = refl
grow-exact (suc h) (suc r) n p = cong-suc (grow-exact h r n p)

@0 grow-positive : ∀ h r n → change h r ≡ grow n → n ≡ zero → ⊥
grow-positive _ zero _ () _
grow-positive zero (suc r) _ refl ()
grow-positive (suc h) (suc r) n p = grow-positive h r n p

-- Check all workers' segments in increasing order before saving. The
-- comparison runs on host IDs, so use the primitive even for large IDs.
data Range : Set where
  range : Nat → Nat → Range

disjoint : Nat → List Range → Bool
disjoint _ [] = true
disjoint lower (range first count ∷ rs) with first < lower
... | true = false
... | false = disjoint (first + count) rs

private
  @0 at-least : ∀ a b → (b < a) ≡ false → a ≤ b
  at-least zero _ _ = z≤n
  at-least (suc a) zero ()
  at-least (suc a) (suc b) p = s≤s (at-least a b p)

  @0 through : ∀ {a b} c → a ≤ b → a ≤ (b + c)
  through c z≤n = z≤n
  through c (s≤s p) = s≤s (through c p)

  @0 trans : ∀ {a b c} → a ≤ b → b ≤ c → a ≤ c
  trans z≤n _ = z≤n
  trans (s≤s p) (s≤s q) = s≤s (trans p q)

-- The end (exclusive) of each range precedes every later start, even
-- when the two segments are not neighbours in the sorted list.
data StartsAt : Nat → List Range → Set where
  here : ∀ {s n rs} → StartsAt s (range s n ∷ rs)
  later : ∀ {s r rs} → StartsAt s rs → StartsAt s (r ∷ rs)

@0 lower-bound : ∀ lo rs {s} → disjoint lo rs ≡ true → StartsAt s rs → lo ≤ s
lower-bound lo [] _ ()
lower-bound lo (range b n ∷ rs) ok pos with b < lo in cmp
lower-bound lo (range b n ∷ rs) () pos | true
lower-bound lo (range b n ∷ rs) ok pos | false with pos
...   | here = at-least lo b cmp
...   | later p = trans (through n (at-least lo b cmp)) (lower-bound (b + n) rs ok p)

data Pairwise : List Range → Set where
  empty : Pairwise []
  before : ∀ {b n rs} → (∀ {s} → StartsAt s rs → (b + n) ≤ s) → Pairwise rs → Pairwise (range b n ∷ rs)

@0 no-overlap : ∀ lo rs → disjoint lo rs ≡ true → Pairwise rs
no-overlap _ [] _ = empty
no-overlap lo (range b n ∷ rs) ok with b < lo
no-overlap lo (range b n ∷ rs) () | true
no-overlap lo (range b n ∷ rs) ok | false = before (lower-bound (b + n) rs ok) (no-overlap (b + n) rs ok)

leq : Nat → Nat → Bool
leq zero _ = true
leq (suc _) zero = false
leq (suc m) (suc n) = leq m n

@0 leq-sound : ∀ m n → leq m n ≡ true → m ≤ n
leq-sound zero _ _ = z≤n
leq-sound (suc m) zero ()
leq-sound (suc m) (suc n) p = s≤s (leq-sound m n p)

max : Nat → Nat → Nat
max zero n = n
max (suc m) zero = suc m
max (suc m) (suc n) = suc (max m n)

@0 max-left : ∀ m n → m ≤ max m n
max-left zero _ = z≤n
max-left (suc m) zero = s≤s (refl-≤ m)
  where
    refl-≤ : ∀ k → k ≤ k
    refl-≤ zero = z≤n
    refl-≤ (suc k) = s≤s (refl-≤ k)
max-left (suc m) (suc n) = s≤s (max-left m n)

@0 max-right : ∀ m n → n ≤ max m n
max-right zero n = refl-≤ n
  where
    refl-≤ : ∀ k → k ≤ k
    refl-≤ zero = z≤n
    refl-≤ (suc k) = s≤s (refl-≤ k)
max-right (suc m) zero = z≤n
max-right (suc m) (suc n) = s≤s (max-right m n)

-- The slots exposed to kubelet cover its effective maxPods and every slot
-- that a recorded Pod mapping uses (one past the highest), and never
-- exceed the reservation. Kubelet refuses to start when a recorded
-- mapping lies outside its range, and a Pod slot beyond the reservation
-- would use another owner's IDs.
expose : Nat → Nat → Nat → Maybe Nat
expose limit used reserved with leq (max limit used) reserved
... | true = just (max limit used)
... | false = nothing

@0 expose-limit : ∀ l u r n → expose l u r ≡ just n → l ≤ n
expose-limit l u r n p with leq (max l u) r
expose-limit l u r .(max l u) refl | true = max-left l u
expose-limit l u r n () | false

@0 expose-used : ∀ l u r n → expose l u r ≡ just n → u ≤ n
expose-used l u r n p with leq (max l u) r
expose-used l u r .(max l u) refl | true = max-right l u
expose-used l u r n () | false

@0 expose-reserved : ∀ l u r n → expose l u r ≡ just n → n ≤ r
expose-reserved l u r n p with leq (max l u) r in fits
expose-reserved l u r .(max l u) refl | true = leq-sound (max l u) r fits
expose-reserved l u r n () | false

-- Retiring a worker's range releases its IDs to other workers. Release
-- only when the worker is absent from the configuration, stopped, holds no
-- process or mount, all its recorded storage is verified, and the
-- operator confirmed. Any missing evidence keeps the reservation.
release : Bool → Bool → Bool → Bool → Bool → Bool → Bool
release false false false false true true = true
release _ _ _ _ _ _ = false

@0 keep-declared : ∀ a b c d e → release true a b c d e ≡ false
keep-declared _ _ _ _ _ = refl

@0 keep-running : ∀ a b c d e → release a true b c d e ≡ false
keep-running false _ _ _ _ = refl
keep-running true _ _ _ _ = refl

@0 keep-processes : ∀ a b c d e → release a b true c d e ≡ false
keep-processes false false _ _ _ = refl
keep-processes false true _ _ _ = refl
keep-processes true _ _ _ _ = refl

@0 keep-mounted : ∀ a b c d e → release a b c true d e ≡ false
keep-mounted false false false _ _ = refl
keep-mounted false false true _ _ = refl
keep-mounted false true _ _ _ = refl
keep-mounted true _ _ _ _ = refl

@0 keep-unverified : ∀ a b c d e → release a b c d false e ≡ false
keep-unverified false false false false _ = refl
keep-unverified false false false true _ = refl
keep-unverified false false true _ _ = refl
keep-unverified false true _ _ _ = refl
keep-unverified true _ _ _ _ = refl

@0 keep-unconfirmed : ∀ a b c d e → release a b c d e false ≡ false
keep-unconfirmed false false false false false = refl
keep-unconfirmed false false false false true = refl
keep-unconfirmed false false false true _ = refl
keep-unconfirmed false false true _ _ = refl
keep-unconfirmed false true _ _ _ = refl
keep-unconfirmed true _ _ _ _ = refl

-- What a keeper does with a running init: just true adopts it, just false
-- replaces it, nothing refuses to start. Replacing kills every process of
-- the worker, so only an otherwise empty one is replaced. A larger
-- reservation alone can wait for that.
start : Bool → Bool → Bool → Bool → Maybe Bool
start true true _ _ = just true
start _ _ _ false = just false
start true false true true = just true
start _ _ _ true = nothing

@0 never-kill-busy : ∀ layout map grown → start layout map grown true ≡ just false → ⊥
never-kill-busy true true _ ()
never-kill-busy true false true ()
never-kill-busy true false false ()
never-kill-busy false _ _ ()

@0 adopt-layout : ∀ layout map grown busy → start layout map grown busy ≡ just true → layout ≡ true
adopt-layout true _ _ _ _ = refl
adopt-layout false _ _ true ()
adopt-layout false _ _ false ()

-- An adopted namespace maps every ID as the reservation does.
@0 adopt-map : ∀ layout grown busy → start layout false grown busy ≡ just true → grown ≡ true
adopt-map _ true _ _ = refl
adopt-map true false true ()
adopt-map true false false ()
adopt-map false false true ()
adopt-map false false false ()

-- The position of a host range determines the IDs inside the worker.
-- Only the last old range can grow without shifting a later mapping.
preserves : List Range → List Range → Bool
preserves [] _ = true
preserves (_ ∷ _) [] = false
preserves (range a n ∷ []) (range b m ∷ ys) with a == b | m < n
... | true | false = true
... | _ | _ = false
preserves (range a n ∷ r ∷ xs) (range b m ∷ ys) with a == b | n == m
... | true | true = preserves (r ∷ xs) ys
... | _ | _ = false

data @0 Maps : List Range → Nat → Nat → Set where
  within : ∀ {a n xs i} → suc i ≤ n → Maps (range a n ∷ xs) i (a + i)
  beyond : ∀ {a n xs i h} → Maps xs i h → Maps (range a n ∷ xs) (n + i) h

private
  @0 same : ∀ a b → (a == b) ≡ true → a ≡ b
  same zero zero _ = refl
  same (suc a) (suc b) p = cong-suc (same a b p)

@0 same-map : ∀ xs ys {i h} → preserves xs ys ≡ true → Maps xs i h → Maps ys i h
same-map [] _ _ ()
same-map (_ ∷ _) [] () _
same-map (range a n ∷ []) (range b m ∷ ys) p pos with a == b in eq | m < n in lt
same-map _ _ () _ | false | _
same-map _ _ () _ | true | true
... | true | false rewrite same a b eq with pos
...   | within fits = within (trans fits (at-least n m lt))
...   | beyond ()
same-map (range a n ∷ r ∷ xs) (range b m ∷ ys) p pos with a == b in eq | n == m in size
same-map _ _ () _ | false | _
same-map _ _ () _ | true | false
... | true | true rewrite same a b eq | same n m size with pos
...   | within fits = within fits
...   | beyond tailMap = beyond (same-map (r ∷ xs) ys p tailMap)

-- Exclusions can overlap one another, so they cannot be added to the
-- sorted, pairwise-disjoint list of all reservations.
apart : Range → Range → Bool
apart (range a n) (range b m) with a < (b + m) | b < (a + n)
... | true | true = false
... | _ | _ = true

data @0 Separate (a n b m : Nat) : Set where
  left : (a + n) ≤ b → Separate a n b m
  right : (b + m) ≤ a → Separate a n b m

@0 outside : ∀ a n b m → apart (range a n) (range b m) ≡ true → Separate a n b m
outside a n b m p with a < (b + m) in ab | b < (a + n) in ba
... | false | _ = right (at-least (b + m) a ab)
... | true | false = left (at-least (a + n) b ba)
outside _ _ _ _ () | true | true
