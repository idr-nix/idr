{-# OPTIONS --erasure #-}

module IDR.IPsec.Foreign where

open import Agda.Builtin.Bool using (Bool)
open import IDR.IPsec.Kernel as Kernel using ()

{-# FOREIGN GHC import qualified IDR.IPsec.Policy as Policy #-}

data LinkAction : Set where
  keep withdraw create replace : LinkAction

{-# COMPILE GHC LinkAction = data Policy.LinkAction (Policy.Keep | Policy.Withdraw | Policy.Create | Policy.Replace) #-}

data Permission : Set where
  allow deny : Permission

{-# COMPILE GHC Permission = data Policy.Permission (Policy.Allow | Policy.Deny) #-}

linkAction : Bool → Bool → Bool → LinkAction
linkAction existing endpoints matches with Kernel.linkAction existing endpoints matches
... | Kernel.keep = keep
... | Kernel.withdraw = withdraw
... | Kernel.create = create
... | Kernel.replace = replace

{-# COMPILE GHC linkAction as linkAction #-}

credentialPermission : Bool → Bool → Permission
credentialPermission local remote with Kernel.credentialPermission local remote
... | Kernel.allow = allow
... | Kernel.deny = deny

{-# COMPILE GHC credentialPermission as credentialPermission #-}
