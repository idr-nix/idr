{-# OPTIONS --safe --erasure #-}

-- A reserved replica can still report ready throughout routing grace.
-- Each registration has one place in the input and supplies at most one
-- witness to the admission transaction.
module IDR.Mesh.Availability where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Maybe using (Maybe; nothing; just)
open import Agda.Builtin.Nat using (Nat; zero; suc)

module _ {A B : Set} (reserved : A → Bool) (observe : A → Maybe B) where

  private
    cons : B → Maybe (List B) → Maybe (List B)
    cons _ nothing = nothing
    cons x (just xs) = just (x ∷ xs)

  witnesses : Nat → List A → Maybe (List B)
  witnesses zero _ = just []
  witnesses (suc n) [] = nothing
  witnesses (suc n) (x ∷ xs) with reserved x
  ... | true = witnesses (suc n) xs
  ... | false with observe x
  ...   | nothing = witnesses (suc n) xs
  ...   | just y = cons y (witnesses n xs)

  data @0 Evidence : Nat → List A → List B → Set where
    done : ∀ {xs} → Evidence zero xs []
    skip : ∀ {n x xs ys} → Evidence n xs ys → Evidence n (x ∷ xs) ys
    take : ∀ {n x y xs ys} → reserved x ≡ false → observe x ≡ just y →
           Evidence n xs ys → Evidence (suc n) (x ∷ xs) (y ∷ ys)

  @0 enough : ∀ n xs ys → witnesses n xs ≡ just ys → Evidence n xs ys
  enough zero _ _ refl = done
  enough (suc n) [] _ ()
  enough (suc n) (x ∷ xs) ys proof with reserved x in free
  ... | true = skip (enough (suc n) xs ys proof)
  ... | false with observe x in observed
  ...   | nothing = skip (enough (suc n) xs ys proof)
  ...   | just y = step (witnesses n xs) refl proof
    where
      step : ∀ tail → witnesses n xs ≡ tail → cons y tail ≡ just ys →
             Evidence (suc n) (x ∷ xs) ys
      step nothing _ ()
      step (just zs) found refl = take free observed (enough n xs zs found)
