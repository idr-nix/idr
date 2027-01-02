{-# LANGUAGE LambdaCase #-}

module Main (main) where

import Data.ByteString qualified as B
import IDR.Common.File (readOptionalFile)
import IDR.Common.Process (limitDescriptors)
import IDR.Common.State (readJson)
import IDR.Connectivity.Diagnostics (display)
import IDR.Connectivity.Engine (run)
import IDR.Connectivity.Kernel (retire)
import IDR.Connectivity.Local (inWorkspace)
import IDR.Connectivity.Types (runtime)
import System.Environment (getArgs)
import System.Exit (die)

main :: IO ()
main =
  getArgs >>= \case
    ["run", file] -> limitDescriptors >> readJson file >>= inWorkspace >>= run
    ["status"] -> status >>= B.putStr
    ["diagnose"] -> status >>= display False
    ["diagnose", "--json"] -> status >>= display True
    ["retire"] -> limitDescriptors >> retire
    _ -> die "usage: idr-connectivity status | diagnose [--json] | run CONFIG | retire"
  where
    status = readOptionalFile (runtime ++ "/status.json") >>= maybe (die "idr-connectivity has no status yet. Check idr-connectivity.service.") pure
