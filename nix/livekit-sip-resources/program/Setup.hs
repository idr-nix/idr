module Main (main) where

import IDR.Cabal.Agda (agdaMain)

main :: IO ()
main = agdaMain "IDR/LiveKit/SIP/Foreign.agda"
