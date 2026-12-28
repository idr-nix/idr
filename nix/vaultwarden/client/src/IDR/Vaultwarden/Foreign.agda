{-# OPTIONS --erasure #-}

module IDR.Vaultwarden.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.Vaultwarden.Kernel as K

{-# FOREIGN GHC import qualified IDR.Vaultwarden.Types as T #-}

data State : Set where
  absent invited accepted confirmed revoked : State
{-# COMPILE GHC State = data T.State (T.Absent | T.Invited | T.Accepted | T.Confirmed | T.Revoked) #-}

data Mark : Set where
  unmarked ours retired foreign : Mark
{-# COMPILE GHC Mark = data T.Mark (T.Unmarked | T.Ours | T.Retired | T.Foreign) #-}

data Role : Set where
  user elevated owner : Role
{-# COMPILE GHC Role = data T.Role (T.User | T.Elevated | T.Owner) #-}

data Action : Set where
  leave invite adopt maintain await confirm restore revoke byHand conflict protected : Action
{-# COMPILE GHC Action = data T.Action (T.Leave | T.Invite | T.Adopt | T.Maintain | T.Await | T.Confirm | T.Restore | T.Revoke | T.ByHand | T.Conflict | T.Protected) #-}

private
  state : State → K.State
  state absent = K.absent
  state invited = K.invited
  state accepted = K.accepted
  state confirmed = K.confirmed
  state revoked = K.revoked

  mark : Mark → K.Mark
  mark unmarked = K.unmarked
  mark ours = K.ours
  mark retired = K.retired
  mark foreign = K.foreign

  role : Role → K.Role
  role user = K.user
  role elevated = K.elevated
  role owner = K.owner

  action : K.Action → Action
  action K.leave = leave
  action K.invite = invite
  action K.adopt = adopt
  action K.maintain = maintain
  action K.await = await
  action K.confirm = confirm
  action K.restore = restore
  action K.revoke = revoke
  action K.byHand = byHand
  action K.conflict = conflict
  action K.protected = protected

decide : Bool → Bool → Bool → Bool → State → Mark → Role → Action
decide c d v a s m r = action (K.decide c d v a (state s) (mark m) (role r))
{-# COMPILE GHC decide as decide #-}
