{-# LANGUAGE OverloadedStrings #-}

-- What the mesh makes of the host's addresses, which the underlay service
-- observes: those it advertises to peers, and when transport changed.
module IDR.Mesh.Addresses
  ( HostAddresses (..),
    addressesFile,
    addressesVersion,
    advertise,
    advertised,
    transportChanged,
    parseAddress,
  )
where

import Data.Containers.ListUtils (nubOrd)
import Data.IP (IP)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Mesh.IP (maxPublicAddresses)
import IDR.Underlay.Addresses

addressesFile :: FilePath
addressesFile = "/run/idr-mesh-addresses/addresses.json"

-- See `encodeState`.
addressesVersion :: Int
addressesVersion = 1

-- With the configured addresses in place of the discovered public ones.
advertise :: [IP] -> HostAddresses -> HostAddresses
advertise configured h =
  h {publicAddresses = take maxPublicAddresses (if null configured then publicAddresses h else nubOrd configured)}

-- The advertised addresses as registrations publish them.
advertised :: HostAddresses -> [Text]
advertised = map (T.pack . renderAddress) . publicAddresses

-- Re-applying sets each direct endpoint again, so WireGuard re-selects its
-- source after a local address or route change. Which end initiates can also
-- change, even while the etcd watch is offline.
transportChanged :: Maybe HostAddresses -> HostAddresses -> Bool
transportChanged previous current = fmap transport previous /= Just (transport current)
  where
    transport h = (localAddresses h, routing h, null (publicAddresses h))
