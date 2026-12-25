module Step (Step (..)) where

data Step = Add | Keep | Renew | Full | Collision | Superseded deriving (Eq, Show)
