{-# OPTIONS --erasure #-}

module ForeignPolicy where

open import Agda.Builtin.Bool using (Bool)
import Policy as P

permits : Bool → Bool → Bool → Bool → Bool
permits = P.permits
{-# COMPILE GHC permits as permits #-}

replace : Bool → Bool → Bool → Bool → Bool
replace = P.replace
{-# COMPILE GHC replace as replace #-}

{-# FOREIGN GHC import qualified Types as T #-}

data Outcome : Set where
  waiting succeeded failed gone expired : Outcome
{-# COMPILE GHC Outcome = data T.Outcome (T.Waiting | T.Succeeded | T.Failed | T.Gone | T.Expired) #-}

data Turn : Set where
  free held stopped : Turn
{-# COMPILE GHC Turn = data T.Turn (T.Free | T.Held | T.Stopped) #-}

private
  outcomeIn : Outcome → P.Outcome
  outcomeIn waiting = P.waiting
  outcomeIn succeeded = P.succeeded
  outcomeIn failed = P.failed
  outcomeIn gone = P.gone
  outcomeIn expired = P.expired

  turnIn : Turn → P.Turn
  turnIn free = P.free
  turnIn held = P.held
  turnIn stopped = P.stopped

  turnOut : P.Turn → Turn
  turnOut P.free = free
  turnOut P.held = held
  turnOut P.stopped = stopped

settle : Outcome → Turn
settle o = turnOut (P.settle (outcomeIn o))
{-# COMPILE GHC settle as settle #-}

resume : Bool → Bool → Bool → Turn
resume verified retried replaced = turnOut (P.resume verified retried replaced)
{-# COMPILE GHC resume as resume #-}

grant : Turn → Bool → Bool → Bool
grant t = P.grant (turnIn t)
{-# COMPILE GHC grant as grant #-}

finish : Bool → Bool → Bool
finish = P.finish
{-# COMPILE GHC finish as finish #-}
