-- The type of the kinds that Kernel.agda lists.
module Kinds where

import Data.Text (Text)

-- The version, the name and the plural of the kind.
data Kind = Kind Text Text Text
