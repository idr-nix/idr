{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Providers where

import API
import Control.Monad (forM, forM_, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time
import Protocol

optional :: Value -> IO [Value]
optional Null = pure []
optional v = list v

profile :: Server -> Value -> Maybe Provider
profile cfg pod = case fromJSON @[Value] (at pod ["metadata", "ownerReferences"]) of
  Success [o]
    | txt o ["kind"] == "DaemonSet" ->
        Map.lookup (meta pod "namespace" <> "/" <> txt o ["name"]) cfg.managedInfrastructure
  _ -> Nothing

-- Trust only the rendered volume map and dedicated identity of this
-- installation. The chart may have added non-provider sidecars.
verify :: Provider -> Value -> Value -> IO ()
verify p template pod = do
  let containers v = list (at v ["spec", "containers"])
      describe c = (txt c ["name"], txt c ["image"], privileged c)
      privileged c = at c ["securityContext", "privileged"] == Bool True
  expected <- containers template
  expectedInit <- optional (at template ["spec", "initContainers"])
  forM_ [template, pod] $ \v -> do
    let spec = field v "spec"
    check (txt spec ["serviceAccountName"] == p.serviceAccount) "Unexpected provider ServiceAccount"
    volumes <- list (field spec "volumes")
    check (exactPaths p.hostPaths volumes) "Provider host paths do not match trusted inventory"
    cs <- containers v
    initCs <- optional (field spec "initContainers")
    check (map describe cs == map describe expected && map describe initCs == map describe expectedInit && any privileged cs && field spec "ephemeralContainers" == Null) "Unverified provider containers"
    forM_ (cs ++ initCs) $ \c -> do
      check (field c "volumeDevices" == Null) "Raw device provider"
      mounts <- optional (field c "volumeMounts")
      forM_ mounts $ \m ->
        when (Map.member (txt m ["name"]) p.hostPaths) $
          check (field m "subPathExpr" == Null && field m "subPath" == Null) "Unverified host subpath"
    case p.kind of
      "csi" -> do
        Just driver <- pure p.driver
        check
          ( validName driver
              && Map.lookup "socket-dir" p.hostPaths == Just ("/var/lib/kubelet/plugins/" <> driver)
              && Map.lookup "registration-dir" p.hostPaths == Just "/var/lib/kubelet/plugins_registry"
          )
          "Unverified CSI socket paths"
      "virt-handler" -> do
        let handler c = txt c ["name"] == "virt-handler" && privileged c
        check
          ( txt v ["metadata", "labels", "kubevirt.io"] == "virt-handler"
              && field spec "hostPID" == Bool True
              && any handler cs
              && any ((== "virt-launcher") . flip txt ["name"]) initCs
          )
          "Unverified virt-handler"
        forM_ (filter handler cs) $ \c -> do
          mounts <- list (field c "volumeMounts")
          when (Map.member "idr-pci" p.hostPaths) $
            check (any (\m -> txt m ["name"] == "idr-pci" && field m "readOnly" == Bool True && txt m ["mountPath"] == "/sys/bus/pci/devices") mounts) "Unprotected PCI inventory"
      _ -> fail "Unsupported maintenance provider"

-- The volumes have exactly these host paths by volume name, and no other.
exactPaths :: Map.Map T.Text T.Text -> [Value] -> Bool
exactPaths declared volumes = length paths == Map.size declared && Map.fromList paths == declared
  where
    paths = [(txt x ["name"], txt x ["hostPath", "path"]) | x <- volumes, field x "hostPath" /= Null]

heartbeat :: Value -> IO UTCTime
heartbeat n = case fromJSON (at n ["metadata", "annotations", "kubevirt.io/heartbeat"]) of
  Success stamp -> pure stamp
  Error _ -> fail "Missing KubeVirt heartbeat"

available :: Value -> IO Bool
available n = do
  now <- getCurrentTime
  case fromJSON (at n ["metadata", "annotations", "kubevirt.io/heartbeat"]) of
    Success stamp -> pure (txt n ["metadata", "labels", "kubevirt.io/schedulable"] == "true" && diffUTCTime now stamp >= -5 && diffUTCTime now stamp <= 180)
    Error _ -> pure False

detached :: Server -> [Value] -> [Provider] -> IO Bool
detached cfg nodes providers
  | null drivers = pure True
  | otherwise = do
      records <- get cfg "/apis/storage.k8s.io/v1/volumeattachments" >>= items "VolumeAttachmentList"
      let attached v = txt v ["spec", "nodeName"] `elem` map (flip meta "name") nodes && txt v ["spec", "attacher"] `elem` drivers
      pure (not (any attached records) && all (\n -> all (\key -> at n ["status", key] `elem` [Null, Array mempty]) ["volumesInUse", "volumesAttached"]) nodes)
  where
    -- A host service can stand in for the node plugin on isolated workers.
    drivers = [d | p <- providers, Just d <- [p.driver]] ++ Map.elems cfg.storageClasses

type Inventory = Map.Map T.Text [(T.Text, Integer)]

-- A pool can mix PCI hardware. Keep the inventory from before the first
-- withdrawal, even across rollback and repeated registration attempts.
inventory :: [(Value, Provider)] -> IO Inventory
inventory handlers = fmap Map.fromList $ forM handlers $ \(node, p) -> do
  ok <- available node
  check ok "No fresh source handler heartbeat"
  counts <- forM p.deviceResources $ \device -> do
    let generic = device `elem` ["devices.kubevirt.io/kvm", "devices.kubevirt.io/tun", "devices.kubevirt.io/vhost-net"]
    count <- case at node ["status", "capacity", Key.fromText device] of
      Null -> pure 0
      v | Just n <- quantity False "devices" v, Just n == quantity True "devices" v -> pure n
      _ -> fail "Invalid handler device count"
    check (not generic || count > 0) "Missing generic KubeVirt device"
    pure (device, count)
  pure (meta node "uid", filter ((> 0) . snd) counts)

proof :: Server -> Inventory -> Provider -> Value -> Value -> Maybe UTCTime -> IO ProviderProof
proof cfg inventory' profile' node pod oldBeat = do
  let name = meta node "name"
  check (alive pod && condition pod && txt pod ["status", "phase"] == "Running") "Waiting for Ready provider"
  cs <- list (at pod ["spec", "containers"])
  statuses <- list (at pod ["status", "containerStatuses"])
  ids <-
    mapM
      ( \c -> do
          [s] <- pure [v | v <- statuses, txt v ["name"] == txt c ["name"]]
          Just container <- pure (T.stripPrefix "containerd://" (txt s ["containerID"]))
          check (field s "ready" == Bool True && at s ["state", "running"] /= Null && container /= "") "Provider container is not running"
          pure container
      )
      cs
  sockets <- case profile'.driver of
    Just driver -> do
      registration <- get cfg ("/apis/storage.k8s.io/v1/csinodes/" <> name)
      refs <- list (at registration ["metadata", "ownerReferences"])
      drivers <- list (at registration ["spec", "drivers"])
      check
        ( alive registration
            && any (\r -> txt r ["kind"] == "Node" && txt r ["uid"] == meta node "uid") refs
            && any (\d -> txt d ["name"] == driver && txt d ["nodeID"] /= "") drivers
        )
        "Waiting for CSI registration"
      pure ["plugins/" <> driver <> "/csi.sock", "plugins_registry/" <> driver <> "-reg.sock"]
    Nothing -> do
      fresh <- available node
      beat <- heartbeat node
      check (fresh && maybe True (< beat) oldBeat) "Waiting for a new virt-handler heartbeat"
      Just devices <- pure (Map.lookup (meta node "uid") inventory')
      forM_ devices $ \(device, count) -> do
        let positive key = maybe False (>= count) (quantity False "devices" (at node ["status", key, Key.fromText device]))
        check (positive "capacity" && positive "allocatable") "Waiting for device plugin capacity"
      let socket resource = "device-plugins/kubevirt-" <> maybe (T.replace "/" "-" resource) id (T.stripPrefix "devices.kubevirt.io/" resource) <> ".sock"
      pure (map (socket . fst) devices)
  pure (ProviderProof name (meta pod "uid") ids sockets)
