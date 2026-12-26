module Main (main) where

import IDR.Common.Process (limitDescriptors)
import IDR.LiveKit.Activation (activate)
import IDR.LiveKit.Client (select)
import IDR.LiveKit.Keys (candidates, generate)
import IDR.LiveKit.Restart (retry)
import System.Environment (getArgs)
import System.Exit (die)

main :: IO ()
main = do
  limitDescriptors
  getArgs >>= \case
    ["client", name] -> candidates name
    ["server", declaration] -> generate True declaration
    ["targets", declaration] -> generate False declaration
    ["activate", config] -> activate config
    ["select", config] -> select config
    ["retry", config] -> retry config
    _ -> die "Usage: idr-livekit-keys client NAME | (server|targets|activate|select|retry) FILE"
