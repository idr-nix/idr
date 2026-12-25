{-# OPTIONS --safe --erasure #-}

-- Which channel number of an allocation stands for which peer. The server
-- delivers a datagram by its channel number alone, so a number that it still
-- holds for one peer must never be taken for another.
module IDR.Connectivity.Turn.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.Nat using (Nat; zero; suc; _==_; _<_)

infixr 5 _||_
_||_ : Bool → Bool → Bool
true || _ = true
false || b = b

if_then_else_ : {A : Set} → Bool → A → A → A
if true then a else _ = a
if false then _ else b = b

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

record ⊤ : Set where
  constructor tt

-- The table ------------------------------------------------------------------

-- `until`: the time up to which the server may hold the binding.
record Binding : Set where
  constructor binding
  field
    number : Nat
    peer : Nat
    until : Nat

open Binding public

Table : Set
Table = List Binding

each : (Binding → Nat) → Table → List Nat
each _ [] = []
each f (b ∷ t) = f b ∷ each f t

member : Nat → List Nat → Bool
member _ [] = false
member x (y ∷ ys) = (x == y) || member x ys

prune : (now : Nat) → Table → Table
prune _ [] = []
prune now (b ∷ t) = if now < until b then b ∷ prune now t else prune now t

numberOf : (peer : Nat) → Table → Maybe Nat
numberOf _ [] = nothing
numberOf p (b ∷ t) = if p == peer b then just (number b) else numberOf p t

extend : (peer until : Nat) → Table → Table
extend _ _ [] = []
extend p u (b ∷ t) = binding (number b) (peer b) (if p == peer b then u else until b) ∷ extend p u t

-- The first candidate that the table does not hold.
free : (candidates : List Nat) → Table → Maybe Nat
free [] _ = nothing
free (c ∷ cs) t = if member c (each number t) then free cs t else just c

record Assigned : Set where
  constructor assigned
  field
    chosen : Nat
    table : Table

open Assigned public

private
  take : (until peer : Nat) → Table → Maybe Nat → Maybe Assigned
  take _ _ _ nothing = nothing
  take u p t (just n) = just (assigned n (binding n p u ∷ t))

  choose : (until peer : Nat) → List Nat → Table → Maybe Nat → Maybe Assigned
  choose u p _ t (just n) = just (assigned n (extend p u t))
  choose u p cs t nothing = take u p t (free cs t)

-- The number for a peer, to bind now, and the table that remembers it until
-- `until`: the peer's own number while the server may hold it, else a free one.
-- Nothing when every candidate is held.
assign : (now until peer : Nat) → (candidates : List Nat) → Table → Maybe Assigned
assign now u p cs t = choose u p cs (prune now t) (numberOf p (prune now t))

-- One peer per number, one number per peer -------------------------------------

Distinct : List Nat → Set
Distinct [] = ⊤
Distinct (x ∷ xs) = (member x xs ≡ false) × Distinct xs

Separate : Table → Set
Separate t = Distinct (each number t) × Distinct (each peer t)

private
  neither : ∀ a b → (a || b) ≡ false → (a ≡ false) × (b ≡ false)
  neither false false refl = refl , refl
  neither true _ ()
  neither false true ()

  same : ∀ n → (n == n) ≡ true
  same zero = refl
  same (suc n) = same n

  prune-absent : ∀ f now x t → member x (each f t) ≡ false → member x (each f (prune now t)) ≡ false
  prune-absent _ _ _ [] _ = refl
  prune-absent f now x (b ∷ t) absent with neither (x == f b) (member x (each f t)) absent | now < until b
  ... | _ , later | false = prune-absent f now x t later
  ... | differs , later | true rewrite differs = prune-absent f now x t later

  prune-distinct : ∀ f now t → Distinct (each f t) → Distinct (each f (prune now t))
  prune-distinct _ _ [] _ = tt
  prune-distinct f now (b ∷ t) (absent , rest) with now < until b
  ... | false = prune-distinct f now t rest
  ... | true = prune-absent f now (f b) t absent , prune-distinct f now t rest

  extend-numbers : ∀ p u t → each number (extend p u t) ≡ each number t
  extend-numbers _ _ [] = refl
  extend-numbers p u (_ ∷ t) rewrite extend-numbers p u t = refl

  extend-peers : ∀ p u t → each peer (extend p u t) ≡ each peer t
  extend-peers _ _ [] = refl
  extend-peers p u (_ ∷ t) rewrite extend-peers p u t = refl

  unknown-peer : ∀ p t → numberOf p t ≡ nothing → member p (each peer t) ≡ false
  unknown-peer _ [] _ = refl
  unknown-peer p (b ∷ t) none with p == peer b
  unknown-peer p (b ∷ t) none | false = unknown-peer p t none
  unknown-peer p (b ∷ t) () | true

  free-absent : ∀ cs t n → free cs t ≡ just n → member n (each number t) ≡ false
  free-absent [] _ _ ()
  free-absent (c ∷ cs) t n found with member c (each number t) in held
  free-absent (c ∷ cs) t n found | true = free-absent cs t n found
  free-absent (c ∷ cs) t .c refl | false = held

-- A number never stands for two peers, nor a peer for two numbers.
assign-separate : ∀ now u p cs t r → Separate t → assign now u p cs t ≡ just r → Separate (table r)
assign-separate now u p cs t r (ns , ps) eq
  with prune now t | prune-distinct number now t ns | prune-distinct peer now t ps
... | t' | ns' | ps' with numberOf p t' in known
assign-separate now u p cs t r (ns , ps) refl | t' | ns' | ps' | just n
  rewrite extend-numbers p u t' | extend-peers p u t' = ns' , ps'
assign-separate now u p cs t r (ns , ps) eq | t' | ns' | ps' | nothing with free cs t' in found
assign-separate now u p cs t r (ns , ps) refl | t' | ns' | ps' | nothing | just n =
  (free-absent cs t' n found , ns') , (unknown-peer p t' known , ps')
assign-separate now u p cs t r (ns , ps) () | t' | ns' | ps' | nothing | nothing

-- The number to bind is the one that the new table holds for the peer.
assign-recorded : ∀ now u p cs t r → assign now u p cs t ≡ just r → numberOf p (table r) ≡ just (chosen r)
assign-recorded now u p cs t r eq with prune now t
... | t' with numberOf p t' in known
assign-recorded now u p cs t r refl | t' | just n = extended t' known
  where
    extended : ∀ s → numberOf p s ≡ just n → numberOf p (extend p u s) ≡ just n
    extended [] ()
    extended (b ∷ s) held with p == peer b
    ... | true = held
    ... | false = extended s held
assign-recorded now u p cs t r eq | t' | nothing with free cs t'
assign-recorded now u p cs t r refl | t' | nothing | just n rewrite same p = refl
assign-recorded now u p cs t r () | t' | nothing | nothing

-- What the server may still hold is not forgotten: such a binding is in the
-- new table with the same number and peer.
data Any (P : Binding → Set) : Table → Set where
  here : ∀ {b t} → P b → Any P (b ∷ t)
  there : ∀ {b t} → Any P t → Any P (b ∷ t)

Holds : (number peer : Nat) → Binding → Set
Holds n q b = (number b ≡ n) × (peer b ≡ q)

Live : (now number peer : Nat) → Binding → Set
Live now n q b = ((now < until b) ≡ true) × Holds n q b

private
  prune-keeps : ∀ now n q t → Any (Live now n q) t → Any (Holds n q) (prune now t)
  prune-keeps now n q (b ∷ t) (here (live , held)) rewrite live = here held
  prune-keeps now n q (b ∷ t) (there rest) with now < until b
  ... | true = there (prune-keeps now n q t rest)
  ... | false = prune-keeps now n q t rest

  extend-keeps : ∀ p u n q t → Any (Holds n q) t → Any (Holds n q) (extend p u t)
  extend-keeps p u n q (_ ∷ _) (here held) = here held
  extend-keeps p u n q (_ ∷ t) (there rest) = there (extend-keeps p u n q t rest)

assign-keeps : ∀ now u p cs t r n q → Any (Live now n q) t → assign now u p cs t ≡ just r → Any (Holds n q) (table r)
assign-keeps now u p cs t r n q live eq with prune now t | prune-keeps now n q t live
... | t' | kept with numberOf p t'
assign-keeps now u p cs t r n q live refl | t' | kept | just _ = extend-keeps p u n q t' kept
assign-keeps now u p cs t r n q live eq | t' | kept | nothing with free cs t'
assign-keeps now u p cs t r n q live refl | t' | kept | nothing | just _ = there kept
assign-keeps now u p cs t r n q live () | t' | kept | nothing | nothing
