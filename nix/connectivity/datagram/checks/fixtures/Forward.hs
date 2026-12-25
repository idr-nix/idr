{-# LANGUAGE OverloadedRecordDot #-}

-- Carry the datagrams of two peers over one UDP socket. Arguments: our
-- physical address, the last byte of our virtual addresses, then for each
-- peer its physical address and last byte. Writes the statistics to stdout.
module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Monad (forever)
import Data.ByteString qualified as BS
import Data.IP (IP (..), fromIPv4, fromIPv6b, toIPv4, toIPv6b)
import IDR.Connectivity.Datagram
import Network.Socket
import Network.Socket.ByteString (recvFrom, sendAllTo)
import System.Environment (getArgs)
import System.IO

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  self : own : rest <- getArgs
  let peers (address : byte : more) = (read byte, SockAddrInet 7000 (host address)) : peers more
      peers _ = []
      known = peers rest
      host = tupleToHostAddress . quad . fromIPv4 . read
      quad octets = case map fromIntegral octets of
        [a, b, c, d] -> (a, b, c, d)
        _ -> error "address"
      v4 n = IPv4 (toIPv4 [10, 250, 0, n])
      v6 n = IPv6 (toIPv6b ([0xfd, 0x50] ++ replicate 13 0 ++ [n]))
      lastByte (IPv4 a) = last (fromIPv4 a)
      lastByte (IPv6 a) = last (fromIPv6b a)
  transport <- socket AF_INET Datagram defaultProtocol
  -- A full uplink makes sendAllTo wait.
  setSocketOption transport SendBuffer 32768
  bind transport (SockAddrInet 7000 (host self))
  let send _ _ destination contents = case lookup (lastByte destination) known of
        Just address -> sendAllTo transport (BS.cons (case destination of IPv4 _ -> 4; IPv6 _ -> 6) contents) address
        Nothing -> pure ()
      receive tunnel = forever $ do
        (packet, from) <- recvFrom transport 65535
        case (BS.uncons packet, [n | (n, address) <- known, address == from]) of
          (Just (family, contents), [n]) ->
            let virtual = if family == 4 then v4 else v6
             in inject tunnel (virtual (fromIntegral n)) (virtual (read own)) contents
          _ -> pure ()
  withTunnel "idr-connect" send $ \tunnel -> withAsync (receive tunnel) $ \receiver -> do
    link receiver
    -- Malformed contents and mixed families never reach the kernel.
    inject tunnel (v4 9) (v4 (read own)) (BS.pack [0, 1, 2])
    inject tunnel (v4 9) (v6 (read own)) (BS.replicate 8 1)
    inject tunnel (v4 9) (v4 (read own)) (BS.replicate 65512 1)
    forever $ do
      s <- stats tunnel
      putStrLn (unwords [show s.queued, show s.queuedBytes, show s.oldestSeconds, show s.dropped, show s.ignored, show s.rejected, show s.undelivered])
      threadDelay 100000
