module Main (main) where

import IDR.Common.Process (limitDescriptors)
import IDR.Mesh.Declaration.Run (check, note, record, seal)
import System.Environment (getArgs)
import System.Exit (die, exitWith)

main :: IO ()
main = do
  limitDescriptors
  getArgs >>= \arguments -> case arguments of
    "seal" : target : source : credentials -> seal target source credentials
    ["record", settings] -> record settings
    ["note", settings] -> note settings
    ["check", declaration, value, own] -> check False declaration value own >>= exitWith
    ["check", declaration, value, own, "--json"] -> check True declaration value own >>= exitWith
    _ -> die "Usage: idr-mesh-declaration record SETTINGS | note SETTINGS | seal TARGET DECLARATION [CREDENTIAL...] | check DECLARATION VALUE OWN [--json]"
