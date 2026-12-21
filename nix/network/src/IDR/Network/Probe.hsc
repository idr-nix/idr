{-# LANGUAGE LambdaCase #-}

-- Probe inside the tunnel. Underlay ICMP may be filtered, and an echo
-- outside WireGuard can take a different path from its UDP socket.
module IDR.Network.Probe (measure, minimumMTU) where

#include <sys/socket.h>
#include <netinet/in.h>

import Control.Exception (bracket)
import Control.Monad (unless)
import Crypto.Random (getRandomBytes)
import Data.Bits ((.&.), complement, shiftR)
import Data.ByteString qualified as B
import Data.IP (IP (..), toHostAddress, toHostAddress6)
import Data.Maybe (isJust)
import Network.Socket qualified as S
import Network.Socket.ByteString (recv, send)
import System.Timeout (timeout)

minimumMTU :: IP -> Int
minimumMTU IPv6 {} = 1280
minimumMTU IPv4 {} = 576

address :: IP -> S.SockAddr
address (IPv4 a) = S.SockAddrInet 0 (toHostAddress a)
address (IPv6 a) = S.SockAddrInet6 0 0 (toHostAddress6 a) 0

-- Linux supplies the checksum for raw ICMPv6. ICMPv4 needs its own.
checksum :: B.ByteString -> B.ByteString
checksum bytes = B.pack [fromIntegral (value `shiftR` 8), fromIntegral value]
  where
    value = complement (foldCarry (total 0 0))
    foldCarry n
      | n > 65535 = foldCarry ((n .&. 65535) + (n `shiftR` 16))
      | otherwise = n
    total :: Int -> Int -> Int
    total i acc
      | i >= B.length bytes = acc
      | otherwise = total (i + 2) (acc + 256 * byte i + byte (i + 1))
    byte i = if i < B.length bytes then fromIntegral (B.index bytes i) else 0

measure :: Int -> IP -> Int -> Int -> IO (Maybe Int)
measure device dst current upper = bracket create S.close $ \sock -> do
  -- A fallback route in another namespace or over another device must
  -- never carry an unencrypted probe.
  S.setSocketOption sock (S.SockOpt #{const SOL_SOCKET} #{const SO_BINDTOIFINDEX}) device
  S.setSocketOption sock discovery #{const IP_PMTUDISC_PROBE}
  S.connect sock (address dst)
  let echo size = do
        ident <- getRandomBytes 4
        challenge <- getRandomBytes 16
        let body = ident <> "idr-mtu1" <> challenge <> B.replicate (size - header - 32) 0
            request = B.pack [if v6 then 128 else 8, 0]
            check = if v6 then B.pack [0, 0] else checksum (request <> B.pack [0, 0] <> body)
            packet = request <> check <> body
            wait = do
              -- Allow for IPv4 options and one trailing byte to detect an oversized echo.
              bytes <- recv sock (size + 41)
              let offset = if v6 || B.null bytes then 0 else fromIntegral (B.head bytes .&. 15) * 4
                  reply = B.drop offset bytes
              unless (B.take 2 reply == B.pack [if v6 then 129 else 0, 0] && B.drop 4 reply == body) wait
        sent <- send sock packet
        unless (sent == B.length packet) (fail "Short WireGuard MTU probe")
        isJust <$> timeout 1000000 wait
  discover echo (minimumMTU dst) current upper
  where
    (v6, header, create, discovery) = case dst of
      IPv6 {} -> (True, 40, S.socket S.AF_INET6 S.Raw #{const IPPROTO_ICMPV6}, S.SockOpt #{const IPPROTO_IPV6} #{const IPV6_MTU_DISCOVER})
      IPv4 {} -> (False, 20, S.socket S.AF_INET S.Raw #{const IPPROTO_ICMP}, S.SockOpt #{const IPPROTO_IP} #{const IP_MTU_DISCOVER})

-- A timeout alone cannot distinguish a smaller path from a dead peer.
-- Confirm a loss with a smaller packet between two full-size attempts.
discover :: (Int -> IO Bool) -> Int -> Int -> Int -> IO (Maybe Int)
discover echo low current upper = echo trial >>= \case
  True -> pure (Just trial)
  False
    | current == upper -> reduce
    | otherwise -> echo current >>= \case
        False -> reduce
        True
          | next >= trial -> pure (Just current)
          | otherwise -> echo next >>= \case
              True -> Just <$> search next trial
              False -> pure (Just current)
  where
    -- Above the route MTU, WireGuard rounds the last segment up to
    -- 16 bytes. If this would overshoot the path, confirm a size one
    -- step below it first. From there the top probe needs no padding.
    trial
      | (upper `mod` current) `mod` 16 == 0 = upper
      | otherwise = max low (upper - 16)
    next = current + (upper - current - 1) `mod` 16 + 1
    reduce = echo low >>= \case
      False -> pure Nothing
      True -> echo current >>= \case
        True -> pure (Just current)
        False -> Just <$> search low current
    search good bad
      | mid <= good || mid >= bad = pure good
      | otherwise = echo mid >>= \case
          True -> search mid bad
          False -> search good mid
      where
        mid = bad - 16 * ((bad - good + 16) `div` 32)
