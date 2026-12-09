{-# OPTIONS --safe --erasure #-}

-- The step of a member of a Valkey Cluster that is a primary without slots,
-- such as a new one, from what the other members say of themselves: whom it
-- replicates, or whether it takes its shard's share of the slots.
module IDR.Valkey.Formation where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _<_; _+_)

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

infixr 6 _∧_
infixr 5 _∨_
_∧_ : Bool → Bool → Bool
true ∧ b = b
false ∧ _ = false

_∨_ : Bool → Bool → Bool
true ∨ _ = true
false ∨ b = b

if_then_else_ : {A : Set} → Bool → A → A → A
if true then x else _ = x
if false then _ else y = y

infix 4 _∈_
data _∈_ {A : Set} (x : A) : List A → Set where
  here : ∀ {xs} → x ∈ (x ∷ xs)
  there : ∀ {y xs} → x ∈ xs → x ∈ (y ∷ xs)

-- The slots from the first to the last.
record Range : Set where
  constructor range
  field
    first last : Nat

within : Nat → Range → Bool
within x (range a b) = (a < suc x) ∧ (x < suc b)

-- Whether two ranges share no slot.
apart : Range → Range → Bool
apart (range a b) (range c d) = (b < c) ∨ (d < a)

clear : Range → List Range → Bool
clear s [] = true
clear s (r ∷ rs) = apart s r ∧ clear s rs

data Step : Set where
  -- Replicate the primary of a shard that holds slots and another member
  -- of this member's shard.
  followOwner : Step
  -- Replicate the primary of the shard of this shard's preferred primary,
  -- another member.
  followLeader : Step
  -- Join the cluster with the share of the slots.
  claim : Step
  -- Join the cluster without slots, for those that an operator moves here.
  stay : Step
  -- Ask again.
  wait : Step

-- Whether the member is its shard's preferred primary; whether other
-- members name an owner or a leader to follow; whether every
-- declared member answered; its shard's share, and the slots that the
-- members' views assign.
step : (preferred owner leader complete : Bool) → Maybe Range → List Range → Step
step _ true _ _ _ _ = followOwner
step true false _ true nothing _ = stay
step true false _ true (just share) assigned = if clear share assigned then claim else stay
step true false _ false _ _ = wait
step false false true _ _ _ = followLeader
step false false false _ _ _ = wait

-- A shard added to a running cluster may replicate or join empty.
-- Even a partial view of the slot map cannot give it a slot.
data ⊥ : Set where

expansion-no-claim : ∀ p o l c rs → step p o l c nothing rs ≡ claim → ⊥
expansion-no-claim _ true _ _ _ ()
expansion-no-claim true false _ true _ ()
expansion-no-claim true false _ false _ ()
expansion-no-claim false false true _ _ ()
expansion-no-claim false false false _ _ ()

leads : Step → Bool
leads claim = true
leads stay = true
leads _ = false

-- Only the shard's preferred primary joins as a primary, and only once
-- every member answered and none of its shard holds slots: a member that
-- the network keeps from the others, after it lost its data, does not
-- start a shard of its own.
led : ∀ p o l c s rs → leads (step p o l c s rs) ≡ true → p ≡ true × o ≡ false × c ≡ true
led _ true _ _ _ _ ()
led true false _ true s rs _ = refl , refl , refl
led true false _ false _ _ ()
led false false true _ _ _ ()
led false false false _ _ _ ()

private
  le-lt : ∀ a b c → (a < suc b) ≡ true → (b < c) ≡ true → (a < c) ≡ true
  le-lt _ _ zero _ ()
  le-lt zero _ (suc _) _ _ = refl
  le-lt (suc _) zero (suc _) () _
  le-lt (suc a) (suc b) (suc c) p q = le-lt a b c p q

  lt-le : ∀ a b c → (a < b) ≡ true → (b < suc c) ≡ true → (a < c) ≡ true
  lt-le _ zero _ () _
  lt-le _ (suc _) zero _ ()
  lt-le zero (suc _) (suc _) _ _ = refl
  lt-le (suc a) (suc b) (suc c) p q = lt-le a b c p q

  asym : ∀ a b → (a < b) ≡ true → (b < suc a) ≡ false
  asym _ zero ()
  asym zero (suc _) _ = refl
  asym (suc a) (suc b) p = asym a b p

  and-false : ∀ b → (b ∧ false) ≡ false
  and-false true = refl
  and-false false = refl

  separate : ∀ a b c d x → ((b < c) ∨ (d < a)) ≡ true → ((a < suc x) ∧ (x < suc b)) ≡ true → ((c < suc x) ∧ (x < suc d)) ≡ false
  separate a b c d x gap inside with a < suc x in ax | x < suc b in xb
  separate a b c d x gap () | false | _
  separate a b c d x gap () | true | false
  separate a b c d x gap _ | true | true with b < c in bc
  ... | true rewrite asym x c (le-lt x b c xb bc) = refl
  ... | false rewrite asym d x (lt-le d a x gap ax) = and-false (c < suc x)

  apart-within : ∀ s r x → apart s r ≡ true → within x s ≡ true → within x r ≡ false
  apart-within (range a b) (range c d) = separate a b c d

  clear-∈ : ∀ s {r rs} → clear s rs ≡ true → r ∈ rs → apart s r ≡ true
  clear-∈ s {rs = q ∷ _} ok here with apart s q
  ... | true = refl
  clear-∈ s {rs = q ∷ _} () here | false
  clear-∈ s {rs = q ∷ _} ok (there m) with apart s q
  ... | true = clear-∈ s ok m
  clear-∈ s {rs = q ∷ _} () (there m) | false

-- A member takes no slot that a member's view assigns to a shard.
claims-free : ∀ p o l c s rs → step p o l c (just s) rs ≡ claim → ∀ {r} → r ∈ rs → ∀ x → within x s ≡ true → within x r ≡ false
claims-free _ true _ _ _ _ ()
claims-free true false _ false _ _ ()
claims-free false false true _ _ _ ()
claims-free false false false _ _ _ ()
claims-free true false l true s rs claimed {r} m x inside with clear s rs in ok
claims-free true false l true s rs claimed {r} m x inside | true = apart-within s r x (clear-∈ s ok m) inside
claims-free true false l true s rs () {r} m x inside | false

-- An atomic migration gives a new shard at most its share and cannot
-- drain a donor. The server checks ownership of the ranges at execution.
canMove : (share donor receiver count : Nat) → Bool
canMove zero _ _ _ = false
canMove _ _ _ zero = false
canMove (suc s) d r (suc n) = (suc s + suc n < suc d) ∧ (r + suc n < suc (suc s))

move-bounded : ∀ s d r n → canMove s d r n ≡ true →
  (zero < s) ≡ true × (zero < n) ≡ true × (s + n < suc d) ≡ true × (r + n < suc s) ≡ true
move-bounded zero _ _ _ ()
move-bounded (suc _) _ _ zero ()
move-bounded (suc s) d r (suc n) proof = refl , refl , both (suc s + suc n < suc d) (r + suc n < suc (suc s)) proof
  where
  both : ∀ a b → (a ∧ b) ≡ true → a ≡ true × b ≡ true
  both true b p = refl , p
  both false _ ()
