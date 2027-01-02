-- The machine's uplinks as the kernel reports them, read again after a
-- netlink notification and once a minute in case one was lost.
module IDR.LAN.Interfaces
  ( Selection (..),
    Interface (..),
    Family (..),
    familyOf,
    onLink,
    follow,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Exception (bracket)
import Control.Monad (forever, void, when)
import Data.Aeson (FromJSON)
import Data.Bits ((.&.))
import Data.IP (IP (IPv4, IPv6), fromIPv4, fromIPv6, fromIPv6b, isMatchedTo, makeAddrRange, toIPv6)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import GHC.Generics (Generic)
import IDR.Common.Workspace (Workspace)
import IDR.Common.Workspace qualified as Workspace
import IDR.Netlink (AddressInfo (..), Route (..), addresses, ipv4, ipv6, linkRowsWithFlags, number, routeTable, string, subscribe, withRoute)
import Network.Socket (close)
import Network.Socket.ByteString (recv)
import System.Timeout (timeout)

data Selection = Selection
  { group :: Maybe Int,
    names :: [String]
  }
  deriving (Generic, FromJSON)

data Family = V4 | V6 deriving (Eq, Ord, Show, Enum, Bounded)

data Interface = Interface
  { name :: String,
    -- With any usable address, also a link-local one.
    families :: Set Family,
    -- Those to advertise.
    own :: Set IP,
    -- Destinations reached without a gateway.
    networks :: Set (IP, Int)
  }
  deriving (Eq)

familyOf :: IP -> Family
familyOf (IPv4 _) = V4
familyOf (IPv6 _) = V6

onLink :: Interface -> IP -> Bool
onLink interface ip = routable ip && Set.notMember ip interface.own && any contains interface.networks
  where
    contains (network, bits) = case (network, ip) of
      (IPv4 n, IPv4 a) -> isMatchedTo a (makeAddrRange n bits)
      (IPv6 n, IPv6 a) -> isMatchedTo a (makeAddrRange n bits)
      _ -> False

-- An address that means the same on every interface.
routable :: IP -> Bool
routable (IPv4 a) = case fromIPv4 a of
  0 : _ -> False
  127 : _ -> False
  169 : 254 : _ -> False
  first : _ -> first < 224
  [] -> False
routable (IPv6 a) = case fromIPv6b a of
  0 : _ -> False
  0xfe : second : _ -> second .&. 0xc0 /= 0x80
  first : _ -> first /= 0xff
  [] -> False

observe :: Maybe Workspace -> Selection -> IO (Map Int Interface)
observe workspace selection = withRoute $ \s -> do
  links <- linkRowsWithFlags s $ \index flags attrs -> do
    -- IFLA_IFNAME and IFLA_GROUP
    let name = string 3 attrs
    group <- number 27 attrs
    let -- Up, running and multicast; neither loopback nor point-to-point.
        suitable = flags .&. 0x1059 == 0x1041
        selected
          | selection.group == Nothing && null selection.names = True
          | otherwise = elem name selection.names || (selection.group /= Nothing && group == selection.group)
    pure (index, name, suitable && selected)
  held <- addresses s
  table <- (++) <$> routeTable s ipv4 (const True) <*> routeTable s ipv6 (const True)
  let interface index name =
        Interface
          { name,
            families = Set.fromList [familyOf a.local | a <- usable],
            own,
            networks = maybe reached inside workspace
          }
        where
          usable = [a | a <- held, a.interface == index, not (unusable a)]
          own = Set.fromList [a.local | a <- usable, a.global, routable a.local]
          reached = Set.fromList [n | r <- table, Just n <- [direct index r]]
          -- The VMs of every workspace share a link, and the VMs of one
          -- machine a signing key. A VM's workspace is the first 80 bits of
          -- its address.
          inside w = Set.fromList [(IPv6 (toIPv6 (take 5 groups ++ [0, 0, 0])), 80) | IPv6 a <- Set.toList own, let groups = fromIPv6 a, Workspace.place w groups == groups]
  pure (Map.fromList [(index, interface index name) | (index, name, True) <- links])
  where
    unusable :: AddressInfo -> Bool
    unusable a = a.tentative || a.dadFailed || a.deprecated
    direct :: Int -> Route -> Maybe (IP, Int)
    direct index r = case r.destination of
      Just network | r.direct && r.unicast && r.output == Just index && r.prefixLength > 0 -> Just (network, r.prefixLength)
      _ -> Nothing

follow :: Selection -> (IO (Map Int Interface) -> IO (Map Int Interface)) -> (Map Int Interface -> IO ()) -> IO ()
follow selection measured publish = bracket (subscribe 0 groups) close $ \events -> do
  workspace <- Workspace.current
  let notified = void (recv events 65536)
      -- One change often brings several notifications.
      settle = do
        more <- race (threadDelay 200000) notified
        when (more == Right ()) (threadDelay 100000)
  forever $ do
    measured (observe workspace selection) >>= publish
    changed <- timeout 60000000 notified
    when (changed /= Nothing) settle
  where
    -- RTMGRP_LINK, and the addresses and routes of both families.
    groups = 0x1 + 0x10 + 0x40 + 0x100 + 0x400
