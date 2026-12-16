{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.Netns
  ( create,
    remove,
    allocatePort,
    configureAddress,
    hasAddress,
  )
where

import Control.Monad (forM_, unless, when)
import Data.ByteString.Char8 qualified as BS
import Data.IP (AddrRange, IP (IPv6), IPv6, isMatchedTo)
import Data.IntSet qualified as IntSet
import Data.List (isInfixOf)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Mesh.Common (readOptionalFile)
import IDR.Mesh.Device qualified as D
import IDR.Mesh.IP (parseIP)
import IDR.Mesh.Identity (InstanceId, MeshPrefix, ServiceId, meshAddress, meshPrefixText)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.WireGuard (setPrivateKey)
import IDR.Netlink qualified as NL
import Numeric (readHex)
import System.Exit (ExitCode (..))
import Text.Read (readMaybe)

create :: NS.Workload -> FilePath -> IO ()
create ns privateKey = do
  present <- NS.available handle
  unless present $ fail "The network namespace is not ready"
  exists <- D.present handle
  -- netd runs in the uplink namespace. WireGuard keeps its UDP socket there.
  unless exists $
    NS.runHere ["ip", "link", "add", "dev", "idr-mesh", "netns", NS.path handle, "type", "wireguard"]
  setPrivateKey ns privateKey
  where
    handle = NS.Pinned ns

remove :: NS.Workload -> IO ()
remove ns = do
  -- Close the transport UDP socket even if a straggler keeps the namespace alive.
  pinned <- NS.available handle
  when pinned $ do
    exists <- D.present handle
    when exists $
      NS.run handle ["ip", "link", "delete", "dev", "idr-mesh"]
  where
    handle = NS.Pinned ns

tryPort :: NS.Workload -> Int -> IO Bool
tryPort ns port = do
  set <- tryCommand ["wg", "set", "idr-mesh", "listen-port", show port]
  if set then tryCommand ["ip", "link", "set", "dev", "idr-mesh", "up"] else pure False
  where
    tryCommand args = do
      (status, _, err) <- NS.tryRun (NS.Pinned ns) args ""
      case status of
        ExitSuccess -> pure True
        _
          | ": Address already in use" `isInfixOf` err -> pure False
          | otherwise -> fail (unwords args ++ " failed: " ++ err)

occupiedPorts :: IO IntSet.IntSet
occupiedPorts = do
  tables <- traverse readOptionalFile ["/proc/net/udp", "/proc/net/udp6"]
  let rows = concatMap (drop 1 . BS.lines) (catMaybes tables)
  pure (IntSet.fromList (mapMaybe parseLine rows))
  where
    parseLine row = case BS.words row of
      _ : endpoint : _ ->
        case readHex (BS.unpack (BS.drop 1 (BS.dropWhile (/= ':') endpoint))) of
          [(port, "")] -> Just port
          _ -> Nothing
      _ -> Nothing

allocatePort :: NS.Workload -> Int -> Int -> IO ()
allocatePort namespace first lastPort = do
  unless (1 <= first && first <= lastPort && lastPort <= 65535) $
    fail "Expected a UDP port range with 1 <= FIRST <= LAST <= 65535"
  current <- D.listenPort <$> D.readDevice namespace
  let inRange = current >= first && current <= lastPort
  retained <- if inRange then tryPort namespace current else pure False
  unless retained $ do
    occupied <- occupiedPorts
    pick (filter (`IntSet.notMember` occupied) [first .. lastPort])
  where
    pick [] = fail ("No available mesh UDP port in " ++ show first ++ "-" ++ show lastPort)
    pick (port : rest) = do
      bound <- tryPort namespace port
      unless bound (pick rest)

configureAddress :: NS.Workload -> ServiceId -> MeshPrefix -> InstanceId -> IO ()
configureAddress ns service prefix instanceId = do
  let change op ip' = NS.run (NS.Pinned ns) ["ip", "-6", "address", op, show ip' ++ "/128", "dev", "idr-mesh"]
  assigned <- parsed (meshAddress prefix service instanceId)
  mesh <- maybe (fail "Invalid mesh prefix") pure (readMaybe (T.unpack (meshPrefixText prefix) ++ "::/48"))
  existing <- filter (`isMatchedTo` (mesh :: AddrRange IPv6)) <$> hostAddresses (NS.Pinned ns)
  unless (assigned `elem` existing) $ change "replace" assigned
  forM_ (filter (/= assigned) existing) (change "del")

hasAddress :: NS.Handle -> Text -> IO Bool
hasAddress pin wanted = elem <$> parsed wanted <*> hostAddresses pin

parsed :: Text -> IO IPv6
parsed text = case parseIP (T.unpack text) of
  Just (IPv6 address) -> pure address
  _ -> fail "Invalid mesh address"

-- The /128 addresses of the mesh interface.
hostAddresses :: NS.Handle -> IO [IPv6]
hostAddresses pin = D.inspect . NL.withRouteIn (NS.path pin) $ \s -> do
  device <- NL.interfaceIndex s "idr-mesh"
  found <- NL.addresses s
  pure [address | a <- found, Just a.interface == device, a.prefixLength == 128, IPv6 address <- [a.local]]
