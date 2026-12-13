module Main (main) where

import IDR.Common.State (readJson)
import IDR.Network.Config (checkAddresses)
import IDR.Network.Daemon qualified as Daemon
import IDR.Network.Firewall qualified as Firewall
import IDR.Network.Proxy qualified as Proxy
import IDR.Network.Routing qualified as Routing
import System.Environment (getArgs)
import System.Exit (die)
import Text.Read (readMaybe)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["run"] -> Daemon.serve
    ["release-hosts"] -> Daemon.releaseHosts
    ["retire"] -> Daemon.retire
    ["status"] -> Daemon.status
    ["preflight", file] -> readJson file >>= Daemon.preflight
    ["check", preload, file] -> do
      config <- readJson file
      checkAddresses config
      Routing.check config
      Firewall.check preload config
    ["wait", unit, seconds] | Just n <- readMaybe seconds, n > 0 -> Daemon.waitForUnit unit n
    ["metrics", file] -> Daemon.metrics file
    [action, seconds]
      | action `elem` ["prepare", "commit"],
        Just n <- readMaybe seconds,
        n > 0 ->
          Daemon.request (action == "commit") n
    ["udp", host, port, idle, limit, file]
      | Just seconds <- readMaybe idle,
        Just clients <- readMaybe limit ->
          Proxy.relay host port seconds clients file
    _ -> die "Usage: idr-network status | run | release-hosts | retire | preflight CONFIG | wait UNIT SECONDS | prepare SECONDS | commit SECONDS | metrics FILE | check LKL CONFIG | udp HOST PORT IDLE CLIENTS STATS"
