{-# OPTIONS --safe --erasure #-}

-- A decision of the launcher of a SIP gateway's rtpengine.
module IDR.Sip.Rtpengine.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Nat using (Nat; zero; suc; _<_)

infixr 2 _×_
infixr 4 _,_
record _×_ (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B

-- The seconds after which a handover that failed is tried again, by how
-- often it failed in a row: after half a minute, then twice as long each
-- time, up to half an hour. Each try takes new calls for a few seconds from
-- the running rtpengine.
retryAfter : (failures : Nat) → Nat
retryAfter 0 = 30
retryAfter 1 = 30
retryAfter 2 = 60
retryAfter 3 = 120
retryAfter 4 = 240
retryAfter 5 = 480
retryAfter 6 = 960
retryAfter (suc (suc (suc (suc (suc (suc (suc _))))))) = 1800

-- A retry waits at least half a minute and at most half an hour.
retry-bounded : ∀ n → ((29 < retryAfter n) ≡ true) × ((retryAfter n < 1801) ≡ true)
retry-bounded 0 = refl , refl
retry-bounded 1 = refl , refl
retry-bounded 2 = refl , refl
retry-bounded 3 = refl , refl
retry-bounded 4 = refl , refl
retry-bounded 5 = refl , refl
retry-bounded 6 = refl , refl
retry-bounded (suc (suc (suc (suc (suc (suc (suc _))))))) = refl , refl
