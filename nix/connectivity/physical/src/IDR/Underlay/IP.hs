{-# LANGUAGE OverloadedStrings #-}

module IDR.Underlay.IP (parseIP) where

import Control.Monad (guard)
import Data.IP (IP)
import Data.Text qualified as T
import Network.URI (isIPv4address, isIPv6address)
import Text.Read (readMaybe)

-- iproute converts some malformed groups to zero. Check the literal syntax
-- first, including decimal octets in the dotted tail of an IPv6 address.
parseIP :: String -> Maybe IP
parseIP input = do
  guard (isIPv4address input || isIPv6address input)
  let lastGroup = T.takeWhileEnd (/= ':') (T.pack input)
      canonical octet = octet == "0" || not ("0" `T.isPrefixOf` octet)
  guard (not (T.any (== '.') lastGroup) || all canonical (T.splitOn "." lastGroup))
  readMaybe input
