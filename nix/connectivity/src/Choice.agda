{-# OPTIONS --erasure #-}

module Choice where

open import Agda.Builtin.Bool
open import Agda.Builtin.Equality
open import Agda.Builtin.Nat

-- An unconfirmed candidate never replaces the selected path. A working
-- path yields only to a better path with at least two observations.
switch : Bool → Bool → Nat → Bool
switch _ _ zero = false
switch true _ (suc _) = true
switch false true (suc (suc _)) = true
switch false _ _ = false
{-# COMPILE GHC switch as switch #-}

@0 unconfirmed : ∀ failed better → switch failed better zero ≡ false
unconfirmed _ _ = refl

@0 no-downgrade : ∀ n → switch false false n ≡ false
no-downgrade zero = refl
no-downgrade (suc n) = refl

@0 no-flap : ∀ better → switch false better 1 ≡ false
no-flap false = refl
no-flap true = refl

-- A DHT replica may replay a signed item forever. Its sequence number
-- is also its publication time. Neither replay nor rollback may extend
-- the lifetime of a previously accepted address.
fresh : (oldest latest seen offered : Nat) → Bool
fresh oldest latest seen offered with oldest < offered | latest < offered
... | true | false = seen < offered
... | _ | _ = false
{-# COMPILE GHC fresh as fresh #-}

@0 expired : ∀ lo hi seen n → (lo < n) ≡ false → fresh lo hi seen n ≡ false
expired lo hi seen n old rewrite old = refl

@0 future : ∀ lo hi seen n → (hi < n) ≡ true → fresh lo hi seen n ≡ false
future lo hi seen n ahead rewrite ahead with lo < n
... | false = refl
... | true = refl

@0 no-rollback : ∀ lo hi seen n → (seen < n) ≡ false → fresh lo hi seen n ≡ false
no-rollback lo hi seen n prior with lo < n | hi < n
... | true | false = prior
... | false | _ = refl
... | true | true = refl

-- The local and remote port must agree on who can initiate. A remote
-- listener can answer a local request only if the kernel tracked it.
deliver : Bool → Bool → Bool → Bool
deliver true _ _ = true
deliver false true established = established
deliver false false _ = false
{-# COMPILE GHC deliver as deliver #-}

@0 closed : ∀ remote → deliver false remote false ≡ false
closed true = refl
closed false = refl

@0 unbound : ∀ established → deliver false false established ≡ false
unbound _ = refl
