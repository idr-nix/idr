{-# LANGUAGE NoFieldSelectors #-}

-- Linux rtnetlink dumps. One socket per inspection, with no multicast
-- subscriptions. A partial dump must never be mistaken for absent devices.
module IDR.Network.Netlink (
  inNamespace,
  subscribe,
  DeviceInfo (..),
  Devices,
  inspect,
  Neighbours,
  neighbours,
  linkStats,
  Path (..),
  routes,
  protocolTag,
) where

#include <sys/socket.h>
#include <linux/rtnetlink.h>
#include <linux/if_link.h>
#include <linux/if.h>
#include <linux/if_addr.h>
#include <linux/neighbour.h>

import Control.Monad (mfilter, when)
import Data.Binary.Get
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.IP (IP, toIPv6b)
import Data.List (intercalate)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Set qualified as S
import Data.Word (Word16, Word32, Word64)
import IDR.Netlink (address, attributes, dump, inNamespace, number, readAttr, string, subscribe, withRoute)
import IDR.Netlink qualified as NL
import IDR.Network.Config (Address (..), Device (..), Family (..), Namespace (..))
import Network.Socket (Socket)
import Text.Printf (printf)

query :: Namespace -> (Socket -> IO a) -> IO a
query ns action = inNamespace ns.path (withRoute action)

macAddress :: BS.ByteString -> String
macAddress = intercalate ":" . map (printf "%02x") . BS.unpack

protocolTag :: Int
protocolTag = 178

data DeviceInfo = DeviceInfo
  { nic :: Device,
    index :: Int,
    mtu :: Int,
    usesARP :: Bool,
    peer :: Maybe Int,
    kind :: String,
    parent :: Maybe String,
    mode :: Maybe String,
    mac :: String,
    permanentMac :: Maybe String,
    alias :: String,
    up :: Bool,
    group :: String,
    assigned :: [Address],
    ownedAddresses :: [Address]
  }
  deriving (Eq, Show)

data Path = Path
  { table :: String,
    target :: String,
    nic :: String,
    src :: Maybe String,
    gateway :: Maybe String
  }
  deriving (Eq, Show)

linkInfo :: Int -> Word32 -> Map Word16 BS.ByteString -> Get (Int, Maybe Int, DeviceInfo)
linkInfo index flags attrs = do
  let name = string #{const IFLA_IFNAME} attrs
      has flag = flags .&. flag /= 0
  when (null name) (fail "Link without name")
  Just mtu <- number #{const IFLA_MTU} attrs
  link <- number #{const IFLA_LINK} attrs
  group <- fromMaybe 0 <$> number #{const IFLA_GROUP} attrs
  info <- fromMaybe M.empty <$> readAttr attributes #{const IFLA_LINKINFO} attrs
  let kind = string #{const IFLA_INFO_KIND} info
      details = fromMaybe M.empty <$> readAttr attributes #{const IFLA_INFO_DATA} info
      remote = M.member #{const IFLA_LINK_NETNSID} attrs
      parent = if remote then Nothing else link
      peer = if remote then mfilter (> 0) link else Nothing
  mode <- case kind of
    "macvlan" -> do
      value <- details >>= number #{const IFLA_MACVLAN_MODE}
      pure
        ( value
            >>= flip
              lookup
              [ (#{const MACVLAN_MODE_PRIVATE}, "private"),
                (#{const MACVLAN_MODE_VEPA}, "vepa"),
                (#{const MACVLAN_MODE_BRIDGE}, "bridge"),
                (#{const MACVLAN_MODE_PASSTHRU}, "passthru"),
                (#{const MACVLAN_MODE_SOURCE}, "source")
              ]
        )
    "ipvlan" -> do
      value <- details >>= readAttr getWord16host #{const IFLA_IPVLAN_MODE}
      pure (value >>= flip lookup [(#{const IPVLAN_MODE_L2}, "l2"), (#{const IPVLAN_MODE_L3}, "l3"), (#{const IPVLAN_MODE_L3S}, "l3s")])
    _ -> pure Nothing
  let hardware raw
        | kind == "ip6tnl" && BS.length raw == 16 = show (toIPv6b (map fromIntegral (BS.unpack raw)))
        | otherwise = macAddress raw
      mac = maybe "" hardware (M.lookup #{const IFLA_ADDRESS} attrs)
      permanent = mfilter (/= mac) (hardware <$> M.lookup #{const IFLA_PERM_ADDRESS} attrs)
      alias = string #{const IFLA_IFALIAS} attrs
  pure
    ( index,
      parent,
      DeviceInfo
        (Device name)
        index
        mtu
        (has #{const IFF_BROADCAST} && not (has #{const IFF_POINTOPOINT} || has #{const IFF_NOARP}))
        peer
        kind
        Nothing
        mode
        mac
        permanent
        alias
        (has #{const IFF_UP})
        (show group)
        []
        []
    )

type Devices = Map Device DeviceInfo

inspect :: Namespace -> IO Devices
inspect ns = query ns $ \s -> do
  links <- NL.linkRowsWithFlags s linkInfo
  addresses <- NL.addresses s
  let entry a =
        let addr = Address a.local a.prefixLength
         in ( a.interface,
              ([addr | not (a.tentative || a.dadFailed)], [addr | a.protocol == Just (fromIntegral protocolTag)])
            )
  let byIndex = M.fromList [(i, d.nic.device) | (i, _, d) <- links]
      inventory = M.fromListWith (<>) (map entry (reverse addresses))
      complete (i, parent, d) =
        let (assigned, owned) = M.findWithDefault ([], []) i inventory
         in (d.nic, d {parent = parent >>= flip M.lookup byIndex, assigned = assigned, ownedAddresses = owned})
  pure (M.fromList (map complete links))

type Neighbours = S.Set (Int, IP, String)

neighbours :: Namespace -> IO Neighbours
neighbours ns = query ns $ \s -> S.fromList . catMaybes <$> dump s #{const RTM_GETNEIGH} #{const RTM_NEWNEIGH} 0 entry
 where
  entry = do
    af <- getWord8
    skip 3
    index <- fromIntegral <$> getWord32host
    state <- getWord16host
    skip 2
    attrs <- attributes
    if state .&. #{const NUD_PERMANENT} == 0 || not (elem af [#{const AF_INET}, #{const AF_INET6}])
      then pure Nothing
      else do
        dst <- readAttr (address af) #{const NDA_DST} attrs
        pure ((index,,) <$> dst <*> (macAddress <$> M.lookup #{const NDA_LLADDR} attrs))

routes :: Namespace -> Devices -> Family -> IO [Path]
routes ns devices f = query ns $ \s -> mapMaybe path <$> NL.routes s (if f == V4 then NL.ipv4 else NL.ipv6) protocolTag
 where
  byIndex = M.fromList [(d.index, d.nic.device) | d <- M.elems devices]
  path r = do
    name <- r.output >>= flip M.lookup byIndex
    let target a = show a ++ if r.prefixLength == (if f == V4 then 32 else 128) then "" else "/" ++ show r.prefixLength
    destination <- if r.prefixLength == 0 then Just "default" else target <$> r.destination
    pure (Path (show r.table) destination name (show <$> r.preferredSource) (show <$> r.gateway))

-- The first eight counters in rtnl_link_stats64 are paired RX/TX.
linkStats :: Namespace -> IO [(String, [(String, Word64, Word64)])]
linkStats ns = query ns $ \s -> NL.linkRows s $ \_ _ attrs -> do
  let pair key = (key,,) <$> getWord64host <*> getWord64host
      stats = traverse pair ["packets", "bytes", "errors", "dropped"] <* getRemainingLazyByteString
  counters <- NL.readAttr stats #{const IFLA_STATS64} attrs
  pure (string #{const IFLA_IFNAME} attrs, fromMaybe [] counters)
