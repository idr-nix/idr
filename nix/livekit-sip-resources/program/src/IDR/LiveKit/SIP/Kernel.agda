{-# OPTIONS --safe --erasure #-}

module IDR.LiveKit.SIP.Kernel where

open import Agda.Builtin.Bool using (Bool; true; false)

data Action : Set where
  keep create update remove blocked missing : Action

-- The ledger supplies the only ID we may write. "present" means a
-- successful lookup of that exact ID in the inventory of the same kind.
decide : (owned present wanted changed prune referenced : Bool) → Action
decide false _ true _ _ _ = create
decide false _ false _ _ _ = keep
decide true false true _ _ _ = missing
decide true true true true _ _ = update
decide true true true false _ _ = keep
decide true _ false _ false _ = keep
decide true false false _ true _ = keep
decide true true false _ true true = blocked
decide true true false _ true false = remove

data Authorized : Action → Bool → Bool → Bool → Bool → Set where
  read : ∀ {o p d r} → Authorized keep o p d r
  add : ∀ {p d r} → Authorized create false p d r
  replace : ∀ {d r} → Authorized update true true d r
  delete : Authorized remove true true true false
  protected : Authorized blocked true true true true
  stale : ∀ {d r} → Authorized missing true false d r

@0 safe : ∀ o p w c d r → Authorized (decide o p w c d r) o p d r
safe false _ true _ _ _ = add
safe false _ false _ _ _ = read
safe true false true _ _ _ = stale
safe true true true true _ _ = replace
safe true true true false _ _ = read
safe true true false _ false _ = read
safe true false false _ false _ = read
safe true false false _ true _ = read
safe true true false _ true true = protected
safe true true false _ true false = delete
