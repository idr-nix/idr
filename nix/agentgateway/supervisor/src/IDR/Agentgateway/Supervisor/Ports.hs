-- The TCP ports of the network namespace that the supervisor and its
-- processes share. A process that serves in threads listens on each port
-- several times, all with SO_REUSEPORT, and one that does not listens once,
-- with SO_REUSEADDR. Linux lets neither kind bind a port while connections
-- of the other kind still take it, as connections that a process closed do
-- for up to a minute after it exited, in FIN-WAIT-2 or TIME-WAIT.
module IDR.Agentgateway.Supervisor.Ports
  ( listening,
    lingering,
  )
where

import Data.ByteString.Char8 qualified as BC
import Data.List (nub)
import Data.Maybe (catMaybes, mapMaybe)
import IDR.Common.Log (trySync)
import Numeric (readHex)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.Posix.Files (readSymbolicLink)

-- A socket of /proc/net/tcp or tcp6: its local port, whether it listens, and
-- its inode, which a process's descriptor names.
data Entry = Entry {port :: Int, listens :: Bool, inode :: String}

entries :: IO [Entry]
entries = concat <$> mapM table ["/proc/net/tcp", "/proc/net/tcp6"]
  where
    table file = either (const []) (mapMaybe entry . drop 1 . BC.lines) <$> trySync (BC.readFile file)
    entry line = case BC.words line of
      _ : local : _ : state : _ : _ : _ : _ : _ : node : _ -> case readHex (BC.unpack (BC.takeWhileEnd (/= ':') local)) of
        [(found, "")] -> Just (Entry found (state == "0A") (BC.unpack node))
        _ -> Nothing
      _ -> Nothing

-- The ports that the processes listen on, as their descriptors tell. A
-- process that exited meanwhile has none, and a descriptor that it closed
-- meanwhile is left out.
listening :: [Int] -> IO [Int]
listening processes = do
  sockets <- concat <$> mapM descriptors processes
  nub . map port . filter (\found -> listens found && inode found `elem` sockets) <$> entries
  where
    descriptors process = do
      let directory = "/proc" </> show process </> "fd"
          link file = either (const Nothing) Just <$> trySync (readSymbolicLink (directory </> file))
      named <- either (const []) id <$> trySync (listDirectory directory)
      links <- catMaybes <$> mapM link named
      pure [takeWhile (/= ']') (drop 1 (dropWhile (/= '[') target)) | target <- links, take 7 target == "socket:"]

-- Whether a socket other than a listener takes one of the ports, as a
-- connection that a process closed does.
lingering :: [Int] -> IO Bool
lingering ports = any (\found -> not (listens found) && port found `elem` ports) <$> entries
