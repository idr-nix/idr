{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
import Policy
import Turn
import Recovery

evict release : Bool → Bool → Bool → Bool → Bool
evict = Policy.evict
release = Policy.release
{-# COMPILE GHC evict as evict #-}
{-# COMPILE GHC release as release #-}

migrate : Bool → Bool → Bool → Bool
migrate = Policy.migrate
{-# COMPILE GHC migrate as migrate #-}

restartGuest : Bool → Bool → Bool
restartGuest = Policy.restartGuest
{-# COMPILE GHC restartGuest as restartGuest #-}

skipWait : Bool → Bool → Bool → Bool → Bool → Bool
skipWait = Policy.skipWait
{-# COMPILE GHC skipWait as skipWait #-}

handover : Bool → Bool → Bool
handover = Policy.handover
{-# COMPILE GHC handover as handover #-}

successor : Bool → Bool → Bool → Bool
successor = Policy.successor
{-# COMPILE GHC successor as successor #-}

settled : Bool → Bool → Bool → Bool → Bool
settled = Policy.settled
{-# COMPILE GHC settled as settled #-}

free : Bool → Bool → Bool
free = Policy.free
{-# COMPILE GHC free as free #-}

owns : Bool → Bool → Bool → Bool → Bool
owns = Policy.owns
{-# COMPILE GHC owns as owns #-}
