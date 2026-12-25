module Main (main) where

import Data.Text qualified as T
import IDR.RustFS.Control (control)
import IDR.RustFS.Declaration (readDeclaration)
import IDR.RustFS.Placement (place, pools, retire)
import IDR.RustFS.RestartCheck (restartCheck)
import IDR.RustFS.Start (start)
import System.Environment (getArgs)
import System.Exit (die)
import Text.Read (readMaybe)

-- The units run `idr-rustfs <step> <declaration>`; `place`, `pools` and
-- `retire` run as root with the mesh's directory of the workload.
main :: IO ()
main =
  getArgs >>= \case
    ["place", file, directory] -> readDeclaration file >>= place directory
    ["pools", file, directory] -> readDeclaration file >>= pools directory
    ["retire", file, directory, wanted] -> readDeclaration file >>= \d -> retire directory d (T.pack wanted)
    ["start", file] -> readDeclaration file >>= start
    ["control", file] -> readDeclaration file >>= control
    ["restart-check", file, seconds] | Just limit <- readMaybe seconds -> readDeclaration file >>= restartCheck limit
    _ -> die "Usage: idr-rustfs place <declaration> <mesh directory> | pools <declaration> <mesh directory> | retire <declaration> <mesh directory> <place> | start <declaration> | control <declaration> | restart-check <declaration> <seconds>"
