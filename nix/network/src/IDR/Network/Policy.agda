{-# OPTIONS --safe --erasure #-}

module IDR.Network.Policy where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; zero; suc; _+_; _-_)

-- A failed kernel table lookup falls through to the next rule. Always
-- follow a lookup with an unreachable rule with the identical selector.
module _ {A : Set} where
  data Action : Set where
    lookup reject : A → Action

  compile : List A → List Action
  compile [] = []
  compile (x ∷ xs) = lookup x ∷ reject x ∷ compile xs

  data Result : Set where
    pass block : Result
    route : A → Result

  module _ (matches reachable : A → Bool) where
    run : List Action → Result
    run [] = pass
    run (lookup x ∷ xs) with matches x | reachable x
    ... | true | true = route x
    ... | _ | _ = run xs
    run (reject x ∷ xs) with matches x
    ... | true = block
    ... | false = run xs

    decide : List A → Result
    decide [] = pass
    decide (x ∷ xs) with matches x | reachable x
    ... | false | _ = decide xs
    ... | true | true = route x
    ... | true | false = block

    @0 first-match : ∀ xs → run (compile xs) ≡ decide xs
    first-match [] = refl
    first-match (x ∷ xs) with matches x in m | reachable x
    ... | true | true = refl
    ... | true | false rewrite m = refl
    ... | false | true rewrite m = first-match xs
    ... | false | false rewrite m = first-match xs

  render : {B : Set} → (A → B) → (A → B) → List Action → List B
  render _ _ [] = []
  render use deny (lookup x ∷ xs) = use x ∷ render use deny xs
  render use deny (reject x ∷ xs) = deny x ∷ render use deny xs

-- Only remove resources that we own and that nobody still needs.
retire : Bool → Bool → Bool → Bool
retire true false false = true
retire _ _ _ = false

@0 unrelated : ∀ planned busy → retire false planned busy ≡ false
unrelated _ _ = refl

@0 active : ∀ owner planned → retire owner planned true ≡ false
active false _ = refl
active true false = refl
active true true = refl

@0 idempotent : ∀ owner busy → retire owner true busy ≡ false
idempotent false _ = refl
idempotent true _ = refl

-- Never advertise less than the inner protocol permits. When a full
-- minimum packet fits, spend exactly the remaining space on payload.
tunnelMTU : Nat → Nat → Nat → Nat
tunnelMTU headers minimum outer = minimum + (outer - (headers + minimum))

private
  @0 cancel : ∀ n x → (n + x) - n ≡ x
  cancel zero _ = refl
  cancel (suc n) x = cancel n x

  @0 exhausted : ∀ n x → n - (n + x) ≡ zero
  exhausted zero zero = refl
  exhausted zero (suc _) = refl
  exhausted (suc n) x = exhausted n x

@0 exact : ∀ h m x → tunnelMTU h m ((h + m) + x) ≡ m + x
exact h m x rewrite cancel (h + m) x = refl

@0 at-minimum : ∀ h m n x → h + m ≡ n + x → tunnelMTU h m n ≡ m + zero
at-minimum h m n x eq rewrite eq | exhausted n x = refl
