{-# OPTIONS --safe --erasure #-}

module IDR.IPsec.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

-- The routed link belongs to this pair of endpoints. When the pair
-- disappears or changes, withdraw the old link before installing routes.
data LinkAction : Set where
  keep withdraw create replace : LinkAction

linkAction : (existing endpoints matches : Bool) → LinkAction
linkAction false false _ = keep
linkAction true false _ = withdraw
linkAction false true _ = create
linkAction true true false = replace
linkAction true true true = keep

no-endpoints-withdraw : ∀ matches → linkAction true false matches ≡ withdraw
no-endpoints-withdraw _ = refl

changed-endpoints-replace : linkAction true true false ≡ replace
changed-endpoints-replace = refl

-- A PSK is tried by charon when either endpoint owns it. A site's remote
-- identity therefore must not also identify an endpoint of another PSK site.
data Permission : Set where
  allow deny : Permission

credentialPermission : (remoteIsOtherLocal remoteIsOtherRemote : Bool) → Permission
credentialPermission false false = allow
credentialPermission false true = deny
credentialPermission true _ = deny

shared-identity-denied : ∀ remote → credentialPermission true remote ≡ deny
shared-identity-denied _ = refl
