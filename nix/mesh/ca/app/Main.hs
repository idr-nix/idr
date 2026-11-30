module Main (main) where

import IDR.Common.Process (limitDescriptors)
import IDR.Mesh.CA.Run (certificates, report)
import System.Environment (getArgs)
import System.Exit (die)

main :: IO ()
main = do
  limitDescriptors
  getArgs >>= \arguments -> case arguments of
    ["certificates", directory] -> certificates directory
    ["report", directory] -> report directory
    _ -> die "Usage: idr-mesh-ca certificates|report DIRECTORY"
