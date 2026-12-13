{-# LANGUAGE NoFieldSelectors #-}

-- A veth pair is born down, with MACs derived from the pair. Both guards
-- must exist before either end can carry traffic.
module IDR.Network.Link (local, connect, disconnect, attach, stage, removeStaged, finishRelease, transfer, detach, hardwareDevice, originalDevice, retireNetdevs, clear) where

import Control.Monad (forM_, unless, when)
import Data.IP (IP)
import Data.List (find, intercalate, nub, stripPrefix)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, mapMaybe, maybeToList)
import Data.Set qualified as S
import IDR.Common.File (removeIfExists)
import IDR.Common.State (readSaved)
import IDR.Network.Config
import IDR.Network.Firewall (Guarded, guardedName)
import IDR.Network.Kernel
import IDR.Network.Netlink (DeviceInfo (..), Devices, Neighbours, inspect, protocolTag)
import MAlonzo.Code.IDR.Network.Foreign qualified as Proof
import System.FilePath ((</>))
import System.Posix.Files (fileID, getFileStatus)

macOf :: String -> String
macOf name = intercalate ":" ("02" : [take 2 (drop i (digest name)) | i <- [0, 2 .. 8]])

hardware :: Link -> String
hardware l = macOf (l.owner ++ "-" ++ l.here.label)

localName :: Device
localName = Device "idr-local"

set :: Namespace -> Device -> [String] -> IO ()
set ns d args = ip ns (["link", "set", "dev", d.device] ++ args)

local :: Topology -> Guarded -> IO ()
local spaces guard = do
  let name = guardedName guard
      ns = spaces M.! name
      desired = ns.ipv6 : maybeToList ns.ipv4
      alias = "idr-network-addresses"
      mac = macOf (alias ++ name.label)
      nic = localName.device
  devices <- inspect ns
  forM_ ns.netdevs (observeNetdev ns devices)
  when (name == Name "root") $
    forM_ (M.lookup (Name "physical") spaces) $ \physical ->
      forM_ (M.lookup (Device "idr-physical") devices) (retireLegacy ns physical)
  case M.lookup (Device "lo") devices of
    Just lo | not lo.up -> set ns lo.nic ["up"]
    _ -> pure ()
  let found = M.lookup localName devices
  case found of
    Just d ->
      unless (d.kind == "dummy" && d.mac == mac && (d.alias == alias || null d.alias)) $
        fail ("Unrelated device " ++ name.label ++ "/" ++ nic)
    Nothing -> ip ns ["link", "add", "name", nic, "address", mac, "type", "dummy"]
  unless (maybe False (\d -> d.alias == alias && d.up) found) $ do
    set ns localName ["alias", alias, "addrgenmode", "none"]
    set ns localName ["up"]
  configureAddresses ns localName found desired

-- Preparation precedes networkd. Only claim a device if its name
-- was free before creation. Keep the original index across restarts
-- so a replacement with the same name and kind is left alone.
netdevKey :: Namespace -> Netdev -> IO String
netdevKey ns dev = do
  inode <- fileID <$> getFileStatus ns.path
  pure ("netdev-" ++ digest (show (inode, dev.nic.device, dev.kind) ++ fromMaybe "" dev.configuration))

observeNetdev :: Namespace -> Devices -> Netdev -> IO ()
observeNetdev ns devices dev = do
  key <- netdevKey ns dev
  recorded <- readSaved 1 (runtime </> key) :: IO (Maybe (Maybe Int))
  case (recorded, M.lookup dev.nic devices) of
    (Nothing, Nothing) -> state key (Nothing :: Maybe Int)
    (Just Nothing, Just actual) | actual.kind == kernelKind dev -> state key (Just actual.index)
    _ -> pure ()

kernelKind :: Netdev -> String
kernelKind dev = if dev.kind == "tap" then "tun" else dev.kind

retireNetdevs :: Namespace -> [Netdev] -> IO ()
retireNetdevs ns removed = do
  devices <- inspect ns
  forM_ removed $ \dev -> do
    key <- netdevKey ns dev
    recorded <- readSaved 1 (runtime </> key)
    forM_ (M.lookup dev.nic devices) $ \actual ->
      when (recorded == Just (Just actual.index) && actual.kind == kernelKind dev) $
        ip ns ["link", "delete", "dev", dev.nic.device]
    removeIfExists (runtime </> key)

configureAddresses :: Namespace -> Device -> Maybe DeviceInfo -> [IP] -> IO ()
configureAddresses ns nic old ips = do
  let desired = [Address a (if family a == V4 then 32 else 128) | a <- ips]
      cidr (Address a len) = show a ++ "/" ++ show len
  forM_ desired $ \address@(Address a _) ->
    unless (any (elem address . (.assigned)) old) $
      ip ns (["address", "add", cidr address, "dev", nic.device, "proto", show protocolTag, "noprefixroute"] ++ ["nodad" | family a == V6])
  forM_ (foldMap (.ownedAddresses) old) $ \address ->
    unless (address `elem` desired) (ip ns ["address", "del", cidr address, "dev", nic.device])

clear :: Namespace -> IO ()
clear ns = do
  devices <- inspect ns
  forM_ (M.lookup localName devices) $ \d ->
    when (Proof.retire (d.kind == "dummy" && d.alias == "idr-network-addresses") False False) $
      ip ns ["link", "del", "dev", d.nic.device]

-- physical.rootLink used the same names. Delete only a verified pair,
-- and delete its rules first so interrupted retirement can resume.
retireLegacy :: Namespace -> Namespace -> DeviceInfo -> IO ()
retireLegacy root physical x = when (legacy x "02:69:64:72:00:01") $ do
  peer <- M.lookup (Device "idr-root") <$> inspect physical
  case peer of
    Just y | legacy y "02:69:64:72:00:02" && paired x y -> do
      forM_ [("-4", "10.202.0.1"), ("-6", "fd1d:7068:7973::2")] $ \(flag, source) ->
        forM_ [["pref", "4271", "from", source], ["pref", "32768", "ipproto", "udp"]] $ \selector -> do
          let rule = selector ++ ["table", "4271"]
          found <- feed root (["ip", flag, "rule", "show"] ++ rule) ""
          unless (null found) (ip root ([flag, "rule", "del"] ++ rule))
      ip root ["link", "del", "dev", x.nic.device]
    _ -> fail "Unrelated peer of idr-physical"
  where
    legacy d mac = d.kind == "veth" && d.mac == mac && null d.alias

paired :: DeviceInfo -> DeviceInfo -> Bool
paired x y = x.peer == Just y.index && y.peer == Just x.index

validatePair :: Link -> Maybe DeviceInfo -> Maybe DeviceInfo -> IO ()
validatePair l a b = case (a, b) of
  (Nothing, Nothing) -> pure ()
  (Just x, Just y) | paired x y && owned x l && owned y (reverseLink l) -> pure ()
  _ -> fail ("Refusing to change unrelated link " ++ l.here.label ++ "/" ++ l.local.nic.device)
  where
    owned d link = d.kind == "veth" && d.mac == hardware link && (d.alias == l.owner || null d.alias)

connect :: Topology -> (Guarded, Devices, Neighbours) -> (Guarded, Devices, Neighbours) -> Link -> IO ()
connect spaces (left, here, near) (right, there, far) l = do
  unless (guardedName left == l.here && guardedName right == l.there) (fail "Missing link guards")
  let a = spaces M.! l.here
      b = spaces M.! l.there
      x = M.lookup l.local.nic here
      y = M.lookup l.remote.nic there
  validatePair l x y
  case x of
    Nothing ->
      ip
        a
        [ "link",
          "add",
          "name",
          l.local.nic.device,
          "address",
          hardware l,
          "type",
          "veth",
          "peer",
          "name",
          l.remote.nic.device,
          "netns",
          b.path,
          "address",
          hardware (reverseLink l)
        ]
    _ -> pure ()
  prepare a x l
  prepare b y (reverseLink l)
  forM_ [(a, x, l.local.nic), (b, y, l.remote.nic)] $ \(ns, previous, nic) ->
    unless (maybe False (.up) previous) (set ns nic ["up"])
  neighbours a x near l
  neighbours b y far (reverseLink l)
  where
    prepare ns seen link = do
      let dev = link.local.nic
      unless (maybe False (\d -> d.alias == link.owner && d.group == ownedGroup) seen) $
        set ns dev ["alias", link.owner, "group", ownedGroup, "addrgenmode", "none"]
      configureAddresses ns dev seen [c.local | c <- maybeToList link.local.channel]
      -- OUTPUT DNAT keeps the loopback source until POSTROUTING.
      -- Permit that route only on the veth that carries the alias.
      when link.local.ipv4 $
        sysctl ns ("net/ipv4/conf/" ++ dev.device ++ "/route_localnet") $
          if any (any loopback4 . (.localAddresses)) link.remote.inbound then "1" else "0"
      -- Reverse-path filtering runs before the input hook. On a receiver
      -- with several publishers the unmarked route may use a different
      -- unnumbered veth, even in loose mode.
      when (link.local.ipv4 && link.local.symmetric && not (null link.local.publish)) $
        sysctl ns ("net/ipv4/conf/" ++ dev.device ++ "/src_valid_mark") "1"
    neighbours ns seen current link = do
      let mac = hardware (reverseLink link)
          peers = map snd (addresses spaces link) ++ [c.remote | c <- maybeToList link.local.channel]
      forM_ peers $ \p ->
        unless (maybe False (\d -> S.member (d.index, p, mac) current) seen) $
          ip ns ["neigh", "replace", show p, "lladdr", mac, "nud", "permanent", "dev", link.local.nic.device]

disconnect :: Topology -> Link -> IO ()
disconnect spaces l = do
  let ns = spaces M.! l.here
  devices <- inspect ns
  forM_ (M.lookup l.local.nic devices) $ \d -> do
    b <- M.lookup l.remote.nic <$> inspect (spaces M.! l.there)
    validatePair l (Just d) b
    when (Proof.retire (d.alias == l.owner) False False) $
      ip ns ["link", "delete", "dev", d.nic.device]

deviceMarker :: Interface -> String
deviceMarker d = "idr-network-device-" ++ take 24 (digest key)
  where
    key = case d.origin of
      Hardware mac -> mac
      Virtual {} -> show (identity d)

ownsDevice :: Interface -> DeviceInfo -> Bool
ownsDevice d found = case d.origin of
  Hardware _ -> isJust (originalDevice d found)
  Virtual _ kind _ -> found.kind == kind && found.alias == deviceMarker d

originalDevice :: Interface -> DeviceInfo -> Maybe Device
originalDevice d dev = case d.origin of
  Hardware mac | dev.mac == mac || dev.permanentMac == Just mac -> Device <$> stripPrefix (deviceMarker d ++ "/") dev.alias
  _ -> Nothing

-- Free the target name even for cyclic swaps. The alias and MAC
-- identify a staged NIC after interruption or rollback.
stagedName :: Interface -> Device
stagedName d = Device ("idrv" ++ take 11 (digest (deviceMarker d)))

hardwareDevice :: Interface -> Devices -> Maybe DeviceInfo
hardwareDevice d devices = find (ownsDevice d) (mapMaybe (\nic -> M.lookup nic devices) [d.nic, stagedName d])

stage :: Namespace -> Interface -> IO ()
stage ns d = do
  devices <- inspect ns
  forM_ (M.lookup d.nic devices) $ \dev -> when (ownsDevice d dev) $ do
    set ns dev.nic ["down"]
    set ns d.nic ["name", (stagedName d).device]

-- RTM_NEWLINK can succeed before the ownership alias is written.
ownsStaged :: Interface -> DeviceInfo -> Bool
ownsStaged d v = case d.origin of
  Virtual parent kind mode ->
    ownsDevice d v
      || ( v.kind == kind
             && null v.alias
             && not v.up
             && null v.assigned
             && v.parent == Just parent.device
             && v.mode == Just mode
         )
  Hardware _ -> False

removeStaged :: Namespace -> Interface -> IO ()
removeStaged ns d = do
  devices <- inspect ns
  forM_ (M.lookup (stagedName d) devices) $ \v ->
    when (ownsStaged d v) (ip ns ["link", "delete", "dev", v.nic.device])

-- Moving via the host even briefly would give its network manager
-- the chance to configure the device or start host applications on it.
transfer :: Namespace -> Interface -> Namespace -> Interface -> IO ()
transfer source old dest new = do
  devices <- inspect source
  forM_ (hardwareDevice old devices) $ \device -> unless (source.path == dest.path && device.nic == new.nic) $ do
    occupied <- M.member new.nic <$> inspect dest
    when occupied (fail ("Target device exists: " ++ new.nic.device))
    set source device.nic ["down"]
    let move = if source.path == dest.path then [] else ["netns", dest.path]
    set source device.nic (move ++ ["name", new.nic.device])

-- Only the machine assigns hardware. A move records the original name in
-- the alias, so removing a declaration can return the NIC to its owner.
attach :: Topology -> Name -> Guarded -> Interface -> IO Bool
attach spaces uplink ready d = do
  unless (d.namespace == guardedName ready) (fail "Missing interface guard")
  let dest = spaces M.! d.namespace
      origin = spaces M.! uplink
      root = spaces M.! Name "root"
      nic = d.nic
      alias = deviceMarker d
      finish = set dest nic ["up"] >> pure (null d.expected)
  case d.origin of
    Hardware _ -> transfer dest d dest d
    Virtual {} -> pure ()
  existing <- M.lookup nic <$> inspect dest
  case existing of
    Just found -> do
      unless (ownsDevice d found) $
        fail ("Unrelated device named " ++ nic.device ++ " in " ++ d.namespace.label)
      unless (found.group == assignedGroup) (set dest nic ["group", assignedGroup])
      unless found.up (set dest nic ["up"])
      pure (all (`elem` found.assigned) d.expected)
    Nothing -> case d.origin of
      Hardware mac -> do
        -- A NIC appears in root before the preset processes the udev event.
        candidates <-
          concat
            <$> mapM
              ( \src -> do
                  devices <- inspect src
                  pure [(src, device) | device <- M.elems devices, (device.mac == mac || device.permanentMac == Just mac) && device.kind == ""]
              )
              (nub [root, origin])
        case candidates of
          [] -> pure False
          [(src, found)] -> do
            let mark = alias ++ "/" ++ found.nic.device
            unless (null found.alias || found.alias == mark) (fail ("NIC has another owner: " ++ found.alias))
            set src found.nic ["down"]
            set src found.nic ["alias", mark, "group", assignedGroup]
            set src found.nic ["netns", dest.path, "name", nic.device]
            finish
          _ -> fail ("Several NICs have MAC " ++ mac)
      Virtual parent kind mode -> do
        current <- inspect origin
        if M.notMember parent current
          then pure False
          else do
            let temporary = stagedName d
            case M.lookup temporary current of
              Nothing -> ip origin ["link", "add", "link", parent.device, "name", temporary.device, "type", kind, "mode", mode]
              Just v -> unless (ownsStaged d v) $ fail "Unowned virtual interface"
            set origin temporary ["alias", alias, "group", assignedGroup]
            set origin temporary ["netns", dest.path, "name", nic.device]
            finish

-- The namespace move can complete before the group and alias update.
-- Only finish a release when the original name, MAC and marker all agree.
finishRelease :: Namespace -> String -> Interface -> IO ()
finishRelease dest group d = do
  devices <- inspect dest
  forM_ (M.elems devices) $ \dev ->
    when (originalDevice d dev == Just dev.nic) $
      set dest dev.nic ["group", group, "alias", ""]

detach :: Topology -> Maybe Config -> Interface -> IO ()
detach spaces current d = do
  let ns = spaces M.! d.namespace
  devices <- inspect ns
  let found = case d.origin of
        Hardware _ -> hardwareDevice d devices
        Virtual {} -> M.lookup d.nic devices
  forM_ found $ \dev -> case d.origin of
    Hardware _ -> forM_ (originalDevice d dev) $ \original -> do
      let physical = do
            cfg <- current
            if original `elem` cfg.excludedInterfaces then Nothing else M.lookup (Name "physical") cfg.namespaces
          dest = fromMaybe (spaces M.! Name "root") physical
      set ns dev.nic ["down"]
      set ns dev.nic ["netns", dest.path, "name", original.device]
      finishRelease dest (if isJust physical then "4271" else "0") d
    Virtual {} -> when (ownsDevice d dev) $ ip ns ["link", "delete", "dev", d.nic.device]
