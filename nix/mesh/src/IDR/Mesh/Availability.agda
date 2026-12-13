{-# OPTIONS --safe --erasure #-}

-- Select the witnesses that must survive the admission transaction. A
-- missing report consumes no place in the result. Each registration has
-- one place in the input and can supply at most one witness.
module IDR.Mesh.Availability where

open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; nothing; just)
open import Agda.Builtin.Nat using (Nat; zero; suc)

module _ {A : Set} where

  private
    cons : A → Maybe (List A) → Maybe (List A)
    cons _ nothing = nothing
    cons x (just xs) = just (x ∷ xs)

  witnesses : Nat → List (Maybe A) → Maybe (List A)
  witnesses zero _ = just []
  witnesses (suc n) [] = nothing
  witnesses (suc n) (nothing ∷ xs) = witnesses (suc n) xs
  witnesses (suc n) (just x ∷ xs) = cons x (witnesses n xs)

  data @0 Evidence : Nat → List (Maybe A) → List A → Set where
    done : ∀ {xs} → Evidence zero xs []
    skip : ∀ {n xs ys} → Evidence n xs ys → Evidence n (nothing ∷ xs) ys
    take : ∀ {n x xs ys} → Evidence n xs ys → Evidence (suc n) (just x ∷ xs) (x ∷ ys)

  @0 enough : ∀ n xs ys → witnesses n xs ≡ just ys → Evidence n xs ys
  enough zero _ _ refl = done
  enough (suc n) [] _ ()
  enough (suc n) (nothing ∷ xs) ys proof = skip (enough (suc n) xs ys proof)
  enough (suc n) (just x ∷ xs) ys proof = step (witnesses n xs) refl proof
    where
      step : ∀ tail → witnesses n xs ≡ tail → cons x tail ≡ just ys →
             Evidence (suc n) (just x ∷ xs) ys
      step nothing _ ()
      step (just zs) found refl = take (enough n xs zs found)
