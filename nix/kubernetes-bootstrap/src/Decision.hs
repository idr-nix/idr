-- The types that Kernel.agda decides on.
module Decision where

import Data.Text (Text)

data Class = Component | Authority | Inventory deriving (Eq)

-- The version, the name and the plural of the kind.
data Kind = Kind Class Text Text Text

data Facts = Facts
  { recorded, claimed, declared, terminating, finalizers, loadBalancer, ephemeral, running :: Bool
  }

data Verdict = Leave | Disputed | KeepFinalizers | KeepLoadBalancer | KeepEphemeral | Orphan | Delete
