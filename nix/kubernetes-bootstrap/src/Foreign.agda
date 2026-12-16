{-# OPTIONS --erasure #-}
module Foreign where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.List using (List; []; _∷_)
open import Agda.Builtin.String using (String)
import Kernel

{-# FOREIGN GHC import qualified Decision as T #-}

mayCreate : Bool → Bool → Bool → Bool → Bool
mayCreate = Kernel.mayCreate
{-# COMPILE GHC mayCreate as mayCreate #-}

enforce : Bool → Bool → Bool → Bool → Bool
enforce = Kernel.enforce
{-# COMPILE GHC enforce as enforce #-}

data Class : Set where
  component authority inventory : Class
{-# COMPILE GHC Class = data T.Class (T.Component | T.Authority | T.Inventory) #-}

record Kind : Set where
  constructor kind
  field
    class : Class
    version name plural : String
{-# COMPILE GHC Kind = data T.Kind (T.Kind) #-}

record Facts : Set where
  constructor facts
  field
    recorded claimed declared terminating finalizers loadBalancer ephemeral running : Bool
{-# COMPILE GHC Facts = data T.Facts (T.Facts) #-}

data Verdict : Set where
  leave disputed keepFinalizers keepLoadBalancer keepEphemeral orphan delete : Verdict
{-# COMPILE GHC Verdict = data T.Verdict (T.Leave | T.Disputed | T.KeepFinalizers | T.KeepLoadBalancer | T.KeepEphemeral | T.Orphan | T.Delete) #-}

private
  classIn : Class → Kernel.Class
  classIn component = Kernel.component
  classIn authority = Kernel.authority
  classIn inventory = Kernel.inventory

  classOut : Kernel.Class → Class
  classOut Kernel.component = component
  classOut Kernel.authority = authority
  classOut Kernel.inventory = inventory

  kindsOut : List Kernel.Kind → List Kind
  kindsOut [] = []
  kindsOut (Kernel.kind c v n p ∷ ks) = kind (classOut c) v n p ∷ kindsOut ks

  verdictOut : Kernel.Verdict → Verdict
  verdictOut Kernel.leave = leave
  verdictOut Kernel.disputed = disputed
  verdictOut Kernel.keepFinalizers = keepFinalizers
  verdictOut Kernel.keepLoadBalancer = keepLoadBalancer
  verdictOut Kernel.keepEphemeral = keepEphemeral
  verdictOut Kernel.orphan = orphan
  verdictOut Kernel.delete = delete

kinds : List Kind
kinds = kindsOut Kernel.kinds
{-# COMPILE GHC kinds as kinds #-}

withdraw : Class → Facts → Verdict
withdraw c (facts r m d t fi lb ep ru) = verdictOut (Kernel.withdraw (classIn c) (Kernel.facts r m d t fi lb ep ru))
{-# COMPILE GHC withdraw as withdraw #-}
