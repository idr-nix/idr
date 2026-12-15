{-# LANGUAGE OverloadedRecordDot #-}

-- Read the links and routes in the controller's own network namespace.
module IDR.IPsec.Tunnels (Owned (..), ownedLinks, installed, groupId, protocol, tunnelMetric) where

#include <linux/if_link.h>
#include <linux/if_tunnel.h>
#include <linux/rtnetlink.h>

import Control.Monad (forM)
import Data.IP (IP (..), makeAddrRange, toIPv4, toIPv6)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import IDR.IPsec.Network (Prefix (..))
import IDR.Netlink qualified as NL

data Owned = Owned {index :: Int, up :: Bool, linkKind :: String, endpoints :: Maybe (IP, IP)}

groupId, protocol, tunnelMetric :: Int
groupId = 1229214257
protocol = 228
tunnelMetric = 128

ownedLinks :: IO (M.Map String Owned)
ownedLinks = NL.withRoute $ \s -> fmap (M.fromList . catMaybes) . NL.linkRows s $ \i active attrs -> do
  group <- NL.number #{const IFLA_GROUP} attrs
  if group /= Just groupId
    then pure Nothing
    else do
      let name = NL.string #{const IFLA_IFNAME} attrs
      info <- fromMaybe M.empty <$> NL.readAttr NL.attributes #{const IFLA_LINKINFO} attrs
      let kind = NL.string #{const IFLA_INFO_KIND} info
      pair <-
        if kind /= "ip6tnl"
          then pure Nothing
          else do
            details <- fromMaybe M.empty <$> NL.readAttr NL.attributes #{const IFLA_INFO_DATA} info
            let endpoint field = NL.readAttr (NL.address NL.ipv6) field details
            local <- endpoint #{const IFLA_IPTUN_LOCAL}
            remote <- endpoint #{const IFLA_IPTUN_REMOTE}
            pure ((,) <$> local <*> remote)
      pure (Just (name, Owned i active kind pair))

installed :: M.Map String Owned -> IO (M.Map String (M.Map Prefix (Maybe IP)))
installed devices = NL.withRoute $ \s -> do
  let byIndex = M.fromList [(index d, name) | (name, d) <- M.toList devices]
  tables <- forM [(NL.ipv4, IPv4 (toIPv4 [0, 0, 0, 0])), (NL.ipv6, IPv6 (toIPv6 (replicate 8 0)))] $ \(family, zero) -> do
    rows <- NL.routes s family protocol
    let entry r = do
          dev <- r.output >>= flip M.lookup byIndex
          dst <- if r.prefixLength == 0 then Just zero else r.destination
          let prefix = case dst of
                IPv4 ip -> Prefix4 (makeAddrRange ip r.prefixLength)
                IPv6 ip -> Prefix6 (makeAddrRange ip r.prefixLength)
          pure (dev, M.singleton prefix r.preferredSource)
    pure (catMaybes [entry r | r <- rows, r.table == #{const RT_TABLE_MAIN}, r.unicast, r.metric == Just tunnelMetric])
  pure (M.fromListWith M.union (concat tables))
