-- The types of Policy.agda in Haskell.
module Types where

data Outcome = Waiting | Succeeded | Failed | Gone | Expired deriving (Eq, Show)

data Turn = Free | Held | Stopped deriving (Eq, Show)
