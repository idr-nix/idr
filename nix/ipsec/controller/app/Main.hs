module Main (main) where

import System.Exit (die)
import IDR.Common.Process (limitDescriptors)
import IDR.IPsec.Routing qualified as Routing
import IDR.IPsec.VPN qualified as VPN
import System.Environment (getArgs)

main :: IO ()
main = do
  limitDescriptors
  getArgs >>= \case
    ["vpn", action, path] -> VPN.run action path
    ["routing", action, path] -> Routing.run action path
    _ -> die "Usage: idr-ipsec-controller (vpn|routing) ACTION PROFILE"
