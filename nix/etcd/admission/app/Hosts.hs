-- The tunnel between the hosts of a cluster's members. A peer that answers
-- stays where it is: WireGuard follows it by itself, and an endpoint that
-- this program forced would take turns with the one that the peer's own
-- packets give. A peer that does not answer is looked for where machine
-- connectivity has found its host, and then again at the address in the
-- configuration. The network daemon chooses among the listed addresses and
-- their ports.
module Hosts (follow) where

import Client (Addresses, readAddresses, watch)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Concurrent.STM
import Control.Exception (bracket)
import Control.Monad (forM_, forever, unless, void, (>=>))
import Data.IORef
import Data.IP (IP (..), IPRange (..), isMatchedTo, toHostAddress6)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (callChild, readChild, tryChild)
import Network.Socket (Family (AF_INET6), SockAddr (SockAddrInet6), SocketType (Datagram), close, defaultProtocol, socket)
import Network.Socket.ByteString (sendTo)
import Settings
import System.Clock (Clock (Realtime), getTime, sec)
import System.Systemd.Daemon (notifyReady)
import System.Timeout (timeout)
import Text.Read (readMaybe)

follow :: Hosts -> IO ()
follow settings = do
  networks <- maybe (fail "Invalid transport network") pure (mapM readMaybe settings.transport)
  -- A start without the list would take every peer off its host's address.
  addresses <- trySync readAddresses >>= newTVarIO . either (const Map.empty) id
  moved <- newIORef Map.empty
  void notifyReady
  race_ (watch addresses) . forever $ do
    listed <- readTVarIO addresses
    trySync (settle settings networks moved listed) >>= either (logLine . describe) pure
    -- A peer that stopped answering changes nothing in the list.
    void . timeout 60000000 . atomically $ readTVar addresses >>= check . (/= listed)

-- When each peer was last moved, in monotonic milliseconds.
type Moved = IORef (Map String Integer)

settle :: Hosts -> [IPRange] -> Moved -> Addresses -> IO ()
settle settings networks moved listed = do
  endpoints <- table "endpoints"
  now <- monotonicMs
  before <- readIORef moved
  let at peer = Map.lookup peer.publicKey endpoints >>= hostOf
      known peer = Map.findWithDefault [] peer.name listed
      fixed peer = (.endpoint) <$> peer.configured
      rested peer = maybe True (\last' -> now - last' >= 60000) (Map.lookup peer.publicKey before)
      move peer endpoint = do
        callChild "wg" ["set", settings.interface, "peer", peer.publicKey, "endpoint", endpoint]
        modifyIORef' moved (Map.insert peer.publicKey now)
        -- A connection keeps the translation of its first packet, and the
        -- packets of the tunnel have the same ports whichever way they are
        -- addressed.
        forM_ (nub (catMaybes [at peer, hostOf endpoint, peer.configured >>= readMaybe . (.host)])) (forget peer.port)
      -- At an address that connectivity gave and lists no more. The list is
      -- also empty while connectivity starts.
      left peer = null (known peer) && maybe False (\ip -> any (inside ip) networks) (at peer)
  quiet <- silent [peer | peer <- settings.peers, not (null (known peer)) || left peer, rested peer]
  unless (null quiet) $ do
    -- Without traffic WireGuard has no session to tell of, even to a peer
    -- that would answer.
    mapM_ (trySync . knock) quiet
    threadDelay 2000000
    still <- silent quiet
    -- A name that does not resolve now keeps no other peer where it is.
    forM_ still $ \peer -> (trySync >=> either (logLine . describe) pure) $ case known peer of
      first : _ | at peer `notElem` map Just (known peer) -> move peer (render peer.port first)
      -- Nothing arrives through what is listed, or nothing is listed.
      _ -> forM_ (fixed peer) (move peer)
  where
    table column = Map.fromList . concatMap (pair . words) . lines <$> readChild "wg" ["show", settings.interface, column]
    pair [key, value] = [(key, value)]
    pair _ = []
    -- WireGuard renews a session that is in use every two minutes.
    silent peers = do
      handshakes <- table "latest-handshakes"
      clock <- fromIntegral . sec <$> getTime Realtime
      let answers peer = maybe False (\seen -> clock - seen < (150 :: Integer)) (Map.lookup peer.publicKey handshakes >>= readMaybe)
      pure (filter (not . answers) peers)

-- A datagram into the tunnel, for WireGuard to begin a session with.
knock :: Host -> IO ()
knock peer = forM_ (take 1 peer.addresses) $ \address ->
  forM_ (readMaybe address) $ \ip ->
    bracket (socket AF_INET6 Datagram defaultProtocol) close $ \s ->
      void (sendTo s "\0" (SockAddrInet6 9 0 (toHostAddress6 ip) 0))

render :: Int -> IP -> String
render port ip@(IPv6 _) = "[" ++ show ip ++ "]:" ++ show port
render port ip = show ip ++ ":" ++ show port

forget :: Int -> IP -> IO ()
forget port ip = forM_ [("--orig-src", "--sport"), ("--orig-dst", "--dport")] $ \(address, side) ->
  tryChild "conntrack" ["--delete", "--family", family, "--proto", "udp", address, show ip, side, show port] ""
  where
    family = case ip of
      IPv4 _ -> "ipv4"
      IPv6 _ -> "ipv6"

-- The address of an endpoint as wg prints it, unless it is a name or none.
hostOf :: String -> Maybe IP
hostOf endpoint = readMaybe (filter (`notElem` ['[', ']']) (reverse (drop 1 (dropWhile (/= ':') (reverse endpoint)))))

inside :: IP -> IPRange -> Bool
inside (IPv4 ip) (IPv4Range range) = ip `isMatchedTo` range
inside (IPv6 ip) (IPv6Range range) = ip `isMatchedTo` range
inside _ _ = False
