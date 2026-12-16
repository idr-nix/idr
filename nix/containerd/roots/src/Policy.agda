{-# OPTIONS --safe --erasure #-}

module Policy where

open import Agda.Builtin.Bool using (Bool; false; true)
open import Agda.Builtin.Equality using (_≡_; refl)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.String using (String; primStringEquality)

-- A result of nothing defers the scan. Otherwise it says whether to
-- verify the live daemon before releasing any root. The stop hook runs
-- after the daemon exits and before another start can prepare its root.
scan : String → (stop-hook several : Bool) → Maybe Bool
scan state true _ = just (primStringEquality state "active")
scan state false several with primStringEquality state "active" | primStringEquality state "inactive" | primStringEquality state "failed"
... | true  | _    | _    = live several
  where
  live : Bool → Maybe Bool
  live true  = just true
  live false = nothing
... | false | true | _    = just false
... | false | _    | true = just false
... | false | _    | _    = nothing

-- The timer can run between registering a root and exec, or while
-- systemd is changing state in a way we do not recognise.
@0 defer : ∀ s n → primStringEquality s "active" ≡ false →
  primStringEquality s "inactive" ≡ false → primStringEquality s "failed" ≡ false →
  scan s false n ≡ nothing
defer s n a i f rewrite a | i | f = refl

@0 verify-live : ∀ hook n b → scan "active" hook n ≡ just b → b ≡ true
verify-live true _ _ refl = refl
verify-live false true _ refl = refl
verify-live false false _ ()

-- A shim can serve bundles from different generations. The running
-- process and the saved path for recovery are independent holders.
release : Bool → Bool → Bool → Bool
release true false false = true
release _ _ _ = false

@0 keep-foreign : ∀ running saved → release false running saved ≡ false
keep-foreign _ _ = refl

@0 keep-running : ∀ owned saved → release owned true saved ≡ false
keep-running false _ = refl
keep-running true _ = refl

@0 keep-saved : ∀ owned running → release owned running true ≡ false
keep-saved false _ = refl
keep-saved true true = refl
keep-saved true false = refl
