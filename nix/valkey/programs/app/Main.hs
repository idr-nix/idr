module Main (main) where

import IDR.Valkey.CheckAcl (checkAcl)
import IDR.Valkey.Declaration (Declaration, readDeclaration)
import IDR.Valkey.Placement (place)
import IDR.Valkey.Rebalance (rebalance)
import IDR.Valkey.Sentinel qualified as Sentinel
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
    ["serve", file] -> launch file Server.await Server.serve
    ["sentinel", file] -> launch file Sentinel.await Sentinel.serve
    [step, file] | Just run <- lookup step steps -> readDeclaration file >>= run
    _ -> die ("Usage: idr-valkey place <declaration> <mesh directory> or idr-valkey <step> <declaration>, with a step of " <> unwords ("check-acl" : "serve" : "sentinel" : map fst steps))
  where
    steps =
      [ ("join", Server.joinMembers),
        ("rebalance", rebalance),
        ("reload", Server.reload),
        ("stop", Server.stop),
        ("ready", Server.ready)
      ]

-- A reload can change the declaration while the member waits for its peers.
launch :: FilePath -> (Declaration -> IO a) -> (a -> Declaration -> IO ()) -> IO ()
launch file await serve = do
  found <- readDeclaration file >>= await
  readDeclaration file >>= serve found
