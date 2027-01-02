module Main (main) where

import Client (follow)
import Data.Map.Strict qualified as Map
import Hosts qualified
import IDR.Common.Process (limitDescriptors)
import Launch
import Server (serve)
import Settings
import System.Environment (getArgs)
import System.Exit (die)

main :: IO ()
main =
  getArgs >>= \case
    ["open-server", path] -> do
      s <- server path
      socket <- listener s.registrationPort
      launch s.interface [s.interface] [socket] ["server", path]
    ["server", path, fd] -> do
      limitDescriptors
      s <- server path
      adopt fd >>= serve s
    ["open-client", path] -> do
      c <- client path
      let interfaces = Map.keys c.endpoints
      sockets <- mapM (const dialer) interfaces
      launch c.prefix interfaces sockets ["client", path]
    "client" : path : fds -> do
      limitDescriptors
      c <- client path
      mapM adopt fds >>= follow c
    ["retire", prefix] -> retire prefix
    ["hosts", path] -> do
      limitDescriptors
      load (\h -> (h :: Hosts).version) path >>= Hosts.follow
    _ -> die "Usage: idr-etcd-admission open-server CONFIG | open-client CONFIG | retire PREFIX | hosts CONFIG"
  where
    server = load (\s -> (s :: Server).version)
    client = load (\c -> (c :: Client).version)
