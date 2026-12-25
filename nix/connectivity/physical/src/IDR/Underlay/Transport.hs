{-# LANGUAGE OverloadedStrings #-}

module IDR.Underlay.Transport (Prefix, prefix, network, aliasIn) where

import Control.Monad (guard)
import Data.Aeson (FromJSON (parseJSON), withText)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IP (AddrRange, IPv6, addr, fromIPv6b, makeAddrRange, mlen, toIPv6b)
import Data.Text qualified as T
import Text.Read (readMaybe)

newtype Prefix = Prefix {network :: AddrRange IPv6}

prefix :: String -> Maybe Prefix
prefix value = do
  guard (length value == 14 && take 2 value == "fd" && length (filter (== ':') value) == 2)
  ip <- readMaybe (value ++ "::")
  pure (Prefix (makeAddrRange ip 48))

instance FromJSON Prefix where
  parseJSON = withText "transport IPv6 prefix" $ \value ->
    maybe (fail "Expected three groups of an IPv6 ULA /48") pure (prefix (T.unpack value))

-- The same key supplies the suffix on every machine. During a prefix
-- change we also need to recognize our own address on the old network.
aliasIn :: AddrRange IPv6 -> ByteString -> IPv6
aliasIn range key = toIPv6b (bytes ++ map fromIntegral (B.unpack (B.take (16 - width) key)))
  where
    width = mlen range `div` 8
    bytes = take width (fromIPv6b (addr range))
