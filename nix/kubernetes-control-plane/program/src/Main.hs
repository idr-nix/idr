{-# LANGUAGE LambdaCase #-}

module Main (main) where

import Authorities qualified
import System.Environment (getArgs)
import System.Exit (die)
import System.Posix.Process (executeFile)
import Versions qualified

main :: IO ()
main =
  getArgs >>= \case
    "version" : "exec" : file : binary : args -> do
      selected <- takeWhile (/= '\n') <$> readFile file
      executeFile binary False (("--emulated-version=" ++ selected) : args) Nothing
    ["version", action, file] -> Versions.run action file
    ["authorities", "settle", settings] -> Authorities.settle settings
    ["authorities", "follow", settings] -> Authorities.follow settings
    _ -> die "Usage: idr-kubernetes-control-plane version check|start|ready|stop|follow FILE | version exec FILE PROGRAM [ARGUMENT...] | authorities settle|follow SETTINGS"
