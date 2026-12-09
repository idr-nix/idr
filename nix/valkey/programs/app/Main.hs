module Main (main) where

import IDR.Valkey.CheckAcl (checkAcl)
import IDR.Valkey.Declaration (readDeclaration)
import IDR.Valkey.Placement (place, resolve)
import IDR.Valkey.Rebalance (rebalance)
import IDR.Valkey.Sentinel (sentinelPrepare)
import IDR.Valkey.Server qualified as Server
import System.Environment (getArgs)
import System.Exit (die)

-- The units run `idr-valkey <step> <declaration>`; the build runs
-- `idr-valkey check-acl <declaration>`.
main :: IO ()
main =
  getArgs >>= \case
    ["check-acl", file] -> checkAcl file
    ["place", file, directory] -> readDeclaration file >>= place directory
    [step, file] | Just run <- lookup step steps -> readDeclaration file >>= run
    _ -> die ("Usage: idr-valkey place <declaration> <mesh directory> or idr-valkey <step> <declaration>, with a step of " <> unwords ("check-acl" : map fst steps))
  where
    steps =
      [ ("prepare", \d -> resolve d >>= Server.prepare),
        ("started", \d -> resolve d >>= Server.started),
        ("rebalance", rebalance),
        ("reload", \d -> resolve d >>= Server.reload),
        ("stop", Server.stop),
        ("ready", Server.ready),
        ("sentinel-prepare", sentinelPrepare)
      ]
