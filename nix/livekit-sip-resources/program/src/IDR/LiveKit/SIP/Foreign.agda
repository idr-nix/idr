{-# OPTIONS --erasure #-}

module IDR.LiveKit.SIP.Foreign where

open import Agda.Builtin.Bool using (Bool)
import IDR.LiveKit.SIP.Kernel as K

{-# FOREIGN GHC import qualified IDR.LiveKit.SIP.Types as T #-}

data Action : Set where
  keep create update remove blocked missing : Action
{-# COMPILE GHC Action = data T.Action (T.Keep | T.Create | T.Update | T.Remove | T.Blocked | T.Missing) #-}

private
  action : K.Action → Action
  action K.keep = keep
  action K.create = create
  action K.update = update
  action K.remove = remove
  action K.blocked = blocked
  action K.missing = missing

decide : Bool → Bool → Bool → Bool → Bool → Bool → Action
decide o p w c d r = action (K.decide o p w c d r)
{-# COMPILE GHC decide as decide #-}
