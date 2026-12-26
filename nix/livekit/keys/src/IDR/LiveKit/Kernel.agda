{-# OPTIONS --safe --erasure #-}

module IDR.LiveKit.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.Nat using (Nat; zero; suc)

-- One result per distinct server, and the size of the entire cluster.
complete : Nat → List Bool → Bool
complete zero [] = true
complete (suc n) (true ∷ rest) = complete n rest
complete _ _ = false

data Accepted : Nat → List Bool → Set where
  end : Accepted zero []
  server : ∀ {n rest} → Accepted n rest → Accepted (suc n) (true ∷ rest)

@0 all-accepted : ∀ n answers → complete n answers ≡ true → Accepted n answers
all-accepted zero [] refl = end
all-accepted zero (_ ∷ _) ()
all-accepted (suc _) [] ()
all-accepted (suc _) (false ∷ _) ()
all-accepted (suc n) (true ∷ rest) ok = server (all-accepted n rest ok)

-- The cluster can advertise an ID the machine does not have yet. Keep
-- the last accepted choice across that race and across loss of the watch.
useCurrent : Bool → Bool → Bool → Bool
useCurrent true _ _ = true
useCurrent false true _ = false
useCurrent false false lastCurrent = lastCurrent

@0 no-early-switch : ∀ old → useCurrent false old false ≡ false
no-early-switch true = refl
no-early-switch false = refl

@0 no-reversion-on-loss : useCurrent false false true ≡ true
no-reversion-on-loss = refl

@0 follow-rollback : ∀ last → useCurrent false true last ≡ false
follow-rollback _ = refl
