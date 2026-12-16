{-# LANGUAGE DeriveAnyClass #-}

module Lock (State (..), Stage (..), Decision (..), Position (..)) where

import Data.Aeson (FromJSON, ToJSON)
import GHC.Generics (Generic)

-- The state of the cluster's maintenance turn, as Turn.agda judges it.
data State = Vacant | Cordoning | Available | Posting | Pending | Sealed | Restoring | Releasing deriving (Eq, Show)

data Stage = Acquiring | Draining | Closed | Opening | Retiring deriving (Eq, Generic, FromJSON, ToJSON)

data Decision = ResumeParts | RetirePart | Reopen | SelectLive | RefuseOpen | ConfirmTarget | ConfirmPrior | ConfirmLive | WaitSwitch | CancelPart | CancelLive | RefuseCancel

data Position = ParkedPart | Starting | Finished | Invalid deriving (Eq)
