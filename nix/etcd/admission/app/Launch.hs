-- The privileged part. It opens the UDP sockets and creates the interfaces
-- from the namespace that holds the uplinks, so that encrypted traffic keeps
-- using it. Then it becomes the program, in the private namespace and without
-- the capability to enter another. It reads nothing from the network.
module Launch (launch, listener, dialer, adopt, retire) where

import Control.Monad (forM_, unless, when)
import Data.Aeson (withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.List (isPrefixOf)
import IDR.Common.Process (ChildStderr (..), callChild, limitDescriptors, readProcessBytes)
import IDR.Common.State (decodeJson)
import Network.Socket
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.Posix.IO (FdOption (CloseOnExec), setFdOption)
import System.Posix.Process (executeFile, getProcessID)

-- systemd opened the private namespace as descriptor 3. Children close their
-- descriptors and find it at this process. Interfaces with the prefix are the
-- program's own.
launch :: String -> [String] -> [Socket] -> [String] -> IO ()
launch prefix wanted sockets arguments = do
  limitDescriptors
  namespace <- (\pid -> "/proc/" ++ show pid ++ "/fd/3") <$> getProcessID
  let inside command = ["nsenter", "--net=" ++ namespace, "--"] ++ command
  present <- interfaces inside prefix
  forM_ (filter (`notElem` wanted) present) $ run . inside . delete
  forM_ (filter (`notElem` present) wanted) $ \name ->
    run ["ip", "link", "add", "dev", name, "netns", namespace, "type", "wireguard"]
  self <- getExecutablePath
  descriptors <- mapM (fmap fromIntegral . socketToFd) sockets
  forM_ descriptors $ \fd -> setFdOption fd CloseOnExec False
  let program = ["setpriv", "--inh-caps=-sys_admin,-net_bind_service", "--ambient-caps=-sys_admin,-net_bind_service", "--", self] ++ arguments ++ map show descriptors
  executeFile "nsenter" True (drop 1 (inside program)) Nothing

run :: [String] -> IO ()
run command = callChild (concat (take 1 command)) (drop 1 command)

interfaces :: ([String] -> [String]) -> String -> IO [String]
interfaces inside prefix = do
  let command = inside ["ip", "-json", "link", "show", "type", "wireguard"]
  (status, output) <- readProcessBytes InheritStderr (concat (take 1 command)) (drop 1 command)
  unless (status == ExitSuccess) $ fail "Cannot list the WireGuard interfaces"
  rows <- decodeJson "ip link" output
  filter (prefix `isPrefixOf`) <$> either fail pure (mapM (parseEither (withObject "interface" (.: "ifname"))) rows)

delete :: String -> [String]
delete name = ["ip", "link", "delete", "dev", name]

-- Ends the sessions of the interfaces in this namespace, with their UDP
-- sockets, once their service is gone.
retire :: String -> IO ()
retire prefix = interfaces id prefix >>= mapM_ (run . delete)

-- IPv4 arrives and leaves as mapped addresses.
udp :: IO Socket
udp = do
  s <- socket AF_INET6 Datagram defaultProtocol
  setSocketOption s IPv6Only 0
  pure s

listener :: Int -> IO Socket
listener port = do
  s <- udp
  bind s (SockAddrInet6 (fromIntegral port) 0 (0, 0, 0, 0) 0)
  pure s

dialer :: IO Socket
dialer = udp

adopt :: String -> IO Socket
adopt argument = do
  let fd = read argument
  when (fd < 4) $ fail "Expected a socket"
  setFdOption (fromIntegral fd) CloseOnExec True
  mkSocket fd
