{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
open import Agda.Builtin.Maybe using (Maybe; just; nothing)
open import Agda.Builtin.String using (String)
open import Agda.Builtin.List using (List)
import Policy

{-# FOREIGN GHC import qualified Objects #-}

record Evidence : Set where
  constructor seen
  field
    bound sameAccount marked live approved sameTemplate rawAllowed : Bool
    current offered implemented : Bool
{-# COMPILE GHC Evidence = data Objects.Evidence (Objects.Evidence) #-}

data Denial : Set where
  revoke refuse : String → Denial
{-# COMPILE GHC Denial = data Objects.Denial (Objects.Revoked | Objects.Refused) #-}

authorize : Evidence → Maybe Denial
authorize (seen b a m l p t r c o i) with Policy.authorize (Policy.seen b a m l p t r c o i)
... | nothing = nothing
... | just (Policy.revoke why) = just (revoke why)
... | just (Policy.refuse why) = just (refuse why)
{-# COMPILE GHC authorize as authorize #-}

keeps : Maybe Denial → Bool
keeps nothing = Policy.keeps nothing
keeps (just (revoke why)) = Policy.keeps (just (Policy.revoke why))
keeps (just (refuse why)) = Policy.keeps (just (Policy.refuse why))
{-# COMPILE GHC keeps as keeps #-}

withdraw : Bool → Bool → Bool
withdraw = Policy.withdraw
{-# COMPILE GHC withdraw as withdraw #-}

orphaned : Bool → Bool → Bool → Bool
orphaned = Policy.orphaned
{-# COMPILE GHC orphaned as orphaned #-}

signal : Bool → Bool → Bool → Bool
signal = Policy.signal
{-# COMPILE GHC signal as signal #-}

accept : Bool → Bool → Bool → Bool
accept = Policy.accept
{-# COMPILE GHC accept as accept #-}

recipients : List String → List String → List String
recipients = Policy.recipients
{-# COMPILE GHC recipients as recipients #-}
