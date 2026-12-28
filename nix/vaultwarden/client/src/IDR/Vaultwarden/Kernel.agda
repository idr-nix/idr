{-# OPTIONS --safe --erasure #-}

module IDR.Vaultwarden.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)
open import Agda.Builtin.Equality using (_≡_; refl)

data State : Set where
  absent invited accepted confirmed revoked : State

-- The external ID of a membership: "ours" once the controller manages it,
-- "retired" once the controller has revoked it, "foreign" when it belongs to
-- another directory or names another address.
data Mark : Set where
  unmarked ours retired foreign : Mark

-- Vaultwarden lets only an Owner confirm an elevated member, and nobody
-- revoke an Owner through the directory import.
data Role : Set where
  user elevated owner : Role

-- "adopt" makes a membership ours without giving it access. The last three
-- change nothing and are reported.
data Action : Set where
  leave invite adopt maintain await confirm restore revoke : Action
  byHand conflict protected : Action

admit : (verifies automatic : Bool) → Role → Action
admit true true user = confirm
admit true true elevated = await
admit true true owner = await
admit true false _ = await
admit false _ _ = await

manage : (verifies automatic : Bool) → State → Role → Action
manage _ _ absent _ = invite
manage _ _ invited _ = maintain
manage v a accepted r = admit v a r
manage _ _ confirmed _ = maintain
manage _ _ revoked _ = byHand

claim : State → Action
claim absent = invite
claim invited = adopt
claim accepted = adopt
claim confirmed = adopt
claim revoked = byHand

reclaim : State → Action
reclaim absent = invite
reclaim invited = adopt
reclaim accepted = adopt
reclaim confirmed = adopt
reclaim revoked = restore

wanted : (verifies automatic : Bool) → State → Mark → Role → Action
wanted _ _ s unmarked _ = claim s
wanted v a s ours r = manage v a s r
wanted _ _ s retired _ = reclaim s
wanted _ _ _ foreign _ = conflict

dismiss : Role → Action
dismiss user = revoke
dismiss elevated = revoke
dismiss owner = protected

unwanted : State → Mark → Role → Action
unwanted absent _ _ = leave
unwanted revoked _ _ = leave
unwanted invited ours r = dismiss r
unwanted accepted ours r = dismiss r
unwanted confirmed ours r = dismiss r
unwanted _ unmarked _ = leave
unwanted _ retired _ = leave
unwanted _ foreign _ = leave

decide : (complete declared verifies automatic : Bool) → State → Mark → Role → Action
decide false _ _ _ _ _ _ = leave
decide true true v a s m r = wanted v a s m r
decide true false _ _ s m r = unwanted s m r

data Unclaimed : Mark → Set where
  unmarked : Unclaimed unmarked
  retired : Unclaimed retired

data Active : State → Set where
  invited : Active invited
  accepted : Active accepted
  confirmed : Active confirmed

data Revocable : Role → Set where
  user : Revocable user
  elevated : Revocable elevated

-- What each action requires, in the order of decide's arguments.
data Authorized : Action → (complete declared verifies automatic : Bool) → State → Mark → Role → Set where
  leave : ∀ {c d v a s m r} → Authorized leave c d v a s m r
  byHand : ∀ {v a m r} → Authorized byHand true true v a revoked m r
  conflict : ∀ {v a s r} → Authorized conflict true true v a s foreign r
  protected : ∀ {v a s} → Active s → Authorized protected true false v a s ours owner
  invite : ∀ {v a m r} → Authorized invite true true v a absent m r
  adopt : ∀ {v a s m r} → Active s → Unclaimed m → Authorized adopt true true v a s m r
  maintain : ∀ {v a s r} → Active s → Authorized maintain true true v a s ours r
  await : ∀ {v a r} → Authorized await true true v a accepted ours r
  confirm : Authorized confirm true true true true accepted ours user
  restore : ∀ {v a r} → Authorized restore true true v a revoked retired r
  revoke : ∀ {v a s r} → Active s → Revocable r → Authorized revoke true false v a s ours r

@0 safe-admit : ∀ v a r → Authorized (admit v a r) true true v a accepted ours r
safe-admit true true user = confirm
safe-admit true true elevated = await
safe-admit true true owner = await
safe-admit true false _ = await
safe-admit false _ _ = await

@0 safe-manage : ∀ v a s r → Authorized (manage v a s r) true true v a s ours r
safe-manage _ _ absent _ = invite
safe-manage _ _ invited _ = maintain invited
safe-manage v a accepted r = safe-admit v a r
safe-manage _ _ confirmed _ = maintain confirmed
safe-manage _ _ revoked _ = byHand

@0 safe-claim : ∀ {v a} s r → Authorized (claim s) true true v a s unmarked r
safe-claim absent _ = invite
safe-claim invited _ = adopt invited unmarked
safe-claim accepted _ = adopt accepted unmarked
safe-claim confirmed _ = adopt confirmed unmarked
safe-claim revoked _ = byHand

@0 safe-reclaim : ∀ {v a} s r → Authorized (reclaim s) true true v a s retired r
safe-reclaim absent _ = invite
safe-reclaim invited _ = adopt invited retired
safe-reclaim accepted _ = adopt accepted retired
safe-reclaim confirmed _ = adopt confirmed retired
safe-reclaim revoked _ = restore

@0 safe-dismiss : ∀ {v a s} r → Active s → Authorized (dismiss r) true false v a s ours r
safe-dismiss user s = revoke s user
safe-dismiss elevated s = revoke s elevated
safe-dismiss owner s = protected s

@0 safe-unwanted : ∀ {v a} s m r → Authorized (unwanted s m r) true false v a s m r
safe-unwanted absent _ _ = leave
safe-unwanted revoked _ _ = leave
safe-unwanted invited unmarked _ = leave
safe-unwanted invited ours r = safe-dismiss r invited
safe-unwanted invited retired _ = leave
safe-unwanted invited foreign _ = leave
safe-unwanted accepted unmarked _ = leave
safe-unwanted accepted ours r = safe-dismiss r accepted
safe-unwanted accepted retired _ = leave
safe-unwanted accepted foreign _ = leave
safe-unwanted confirmed unmarked _ = leave
safe-unwanted confirmed ours r = safe-dismiss r confirmed
safe-unwanted confirmed retired _ = leave
safe-unwanted confirmed foreign _ = leave

@0 safe : ∀ c d v a s m r → Authorized (decide c d v a s m r) c d v a s m r
safe false _ _ _ _ _ _ = leave
safe true true _ _ s unmarked r = safe-claim s r
safe true true v a s ours r = safe-manage v a s r
safe true true _ _ s retired r = safe-reclaim s r
safe true true _ _ _ foreign _ = conflict
safe true false _ _ s m r = safe-unwanted s m r

@0 incomplete-changes-nothing : ∀ d v a s m r → decide false d v a s m r ≡ leave
incomplete-changes-nothing _ _ _ _ _ _ = refl

@0 undeclared-unmarked-is-left : ∀ v a s r → decide true false v a s unmarked r ≡ leave
undeclared-unmarked-is-left _ _ absent _ = refl
undeclared-unmarked-is-left _ _ invited _ = refl
undeclared-unmarked-is-left _ _ accepted _ = refl
undeclared-unmarked-is-left _ _ confirmed _ = refl
undeclared-unmarked-is-left _ _ revoked _ = refl

-- Whoever is active under our marker loses access as soon as the declaration
-- ends. Only an Owner is reported instead. Maintain, await and confirm require
-- that marker, and the import that restores a member saves it with the state.
@0 access-can-be-withdrawn : ∀ v a {s} r → Active s → decide true false v a s ours r ≡ dismiss r
access-can-be-withdrawn _ _ _ invited = refl
access-can-be-withdrawn _ _ _ accepted = refl
access-can-be-withdrawn _ _ _ confirmed = refl
