{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Volumes (Get, Destinations, Evidence, Handover (..), ephemeralCSI, preflight, reserve, replacement) where

import API (transient)
import Control.Exception (tryJust)
import Control.Monad (guard, unless)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.Foldable (toList)
import Data.List (nub, sort)
import Data.List.NonEmpty (NonEmpty)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Placement (declaredSelector, sameDemand)
import Protocol (bytes, capabilityLabel, check, validName)
import System.IO.Error (isUserError)
import Text.Read (readMaybe)

type Get = Text -> IO Value

type Destinations = Map Text Text

-- The administrator approved these classes and inline drivers. Admission
-- adds the selector to successors. Only a Pod that stops first can return
-- to its own worker.
data Handover = Handover {approved :: Map Text Text, inline :: Map Text Text, selector :: Object, returning :: Bool}

-- A guest's disks belong to its VirtualMachine, which outlives the
-- instance that a restart replaces.
data Owner = ReplicaSet Text Text | StatefulSet Text Text Text | VirtualMachine Text Text
  deriving (Eq, Generic, FromJSON, ToJSON)

-- Never copy driver attributes or opaque handles into the drain ConfigMap.
data Binding = Binding
  { claim, claimUID, pv, pvUID, storageClass, classUID, driver, driverUID, handleHash :: Text,
    attach, exclusive :: Bool
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

data Evidence = Evidence
  { namespace, sourceUID, sourceNode :: Text,
    owner :: Owner,
    bindings :: NonEmpty Binding,
    mountHash :: Text
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

at :: Value -> [Key] -> Value
at = foldl step
  where
    step (Object o) k = maybe Null id (K.lookup k o)
    step _ _ = Null

txt :: Value -> [Key] -> Text
txt v ks = case at v ks of
  String s -> s
  _ -> ""

meta :: Value -> Key -> Text
meta v k = txt v ["metadata", k]

alive :: Value -> Bool
alive v = meta v "uid" /= "" && at v ["metadata", "deletionTimestamp"] == Null

array :: Value -> [Key] -> [Value]
array v ks = case at v ks of
  Array xs -> toList xs
  _ -> []

storage :: Text
storage = "/apis/storage.k8s.io/v1/"

readObject :: Get -> Text -> Text -> IO Value
readObject get base name = do
  check (validName name) "Invalid storage lookup name"
  v <- get (base <> name)
  check (alive v && meta v "name" == name) ("Missing or terminating " ++ T.unpack (base <> name))
  pure v

-- The caller verifies Pod admission and excludes pre-existing replicas.
-- Also check the live template: a Pod owner reference alone says nothing
-- about which claims the controller will put on the next replica.
controller :: Value -> Maybe Owner
controller p = do
  [ref] <- pure (array p ["metadata", "ownerReferences"])
  let name = txt ref ["name"]
      uid = txt ref ["uid"]
  guard (at ref ["controller"] == Bool True && txt ref ["apiVersion"] == "apps/v1" && validName name && uid /= "")
  case txt ref ["kind"] of
    "ReplicaSet" -> Just (ReplicaSet name uid)
    "StatefulSet" -> Just (StatefulSet name uid (meta p "name"))
    _ -> Nothing

kubevirt :: Text -> Text -> Text
kubevirt ns plural = "/apis/kubevirt.io/v1/namespaces/" <> ns <> "/" <> plural <> "/"

-- The caller has verified the launcher, or the successor of one.
ownerOf :: Get -> Value -> IO (Maybe Owner)
ownerOf get p = case (controller p, array p ["metadata", "ownerReferences"]) of
  (Just o, _) -> pure (Just o)
  (_, [ref])
    | txt p ["metadata", "labels", "kubevirt.io"] == "virt-launcher" && unique "VirtualMachineInstance" ref -> do
        vmi <- readObject get (kubevirt (meta p "namespace") "virtualmachineinstances") (txt ref ["name"])
        pure $ case array vmi ["metadata", "ownerReferences"] of
          [vm] | meta vmi "uid" == txt ref ["uid"] && unique "VirtualMachine" vm -> Just (VirtualMachine (txt vm ["name"]) (txt vm ["uid"]))
          _ -> Nothing
  _ -> pure Nothing
  where
    unique kind ref = at ref ["controller"] == Bool True && txt ref ["apiVersion"] == "kubevirt.io/v1" && txt ref ["kind"] == kind && validName (txt ref ["name"]) && txt ref ["uid"] /= ""

claims :: Value -> [(Text, Text)]
claims pod =
  [ (txt volume ["name"], txt volume ["persistentVolumeClaim", "claimName"])
  | volume@(Object fields) <- array pod ["spec", "volumes"],
    K.member "persistentVolumeClaim" fields
  ]

mounts :: Value -> Text -> [(Text, Value)]
mounts pod volume =
  [ (txt c ["name"], m)
  | c <- array pod ["spec", "containers"],
    m <- array c ["volumeMounts"],
    txt m ["name"] == volume
  ]

devices :: Value -> Text -> [(Text, Text)]
devices pod volume =
  [ (txt c ["name"], txt d ["devicePath"])
  | c <- array pod ["spec", "containers"],
    d <- array c ["volumeDevices"],
    txt d ["name"] == volume
  ]

rawClaims :: Value -> [Text]
rawClaims pod = [name | (volume, name) <- claims pod, not (null (devices pod volume))]

-- Two Pods must never have one image open. On another worker, an exclusive
-- attachment keeps the successor waiting until the source's kubelet has
-- unmapped the device. On the same worker nothing would, and a ReplicaSet
-- starts the successor while the old Pod still stops, so there the cordon has
-- to keep the successor away.
checkRaw :: Handover -> Owner -> Value -> Value -> [Binding] -> IO ()
checkRaw handover owner template pod bindings = unless (null raw) $ do
  check (all (\(label, v) -> at pod ["spec", "nodeSelector", Key.fromText (capabilityLabel label)] == String v) [("isolation", "host"), ("raw-rbd", "v1")]) (name ++ ": a raw block volume moves only with the node selectors for isolation and raw-rbd")
  check (Policy.handover exclusive apart) (name ++ if exclusive then ": its successor could open the raw block volume on the same worker too early" else ": a raw block volume moves only with the access mode ReadWriteOnce or ReadWriteOncePod")
  where
    raw = rawClaims pod
    name = T.unpack (meta pod "namespace" <> "/" <> meta pod "name")
    exclusive = and [b.exclusive | b <- bindings, b.claim `elem` raw]
    apart = case owner of
      ReplicaSet {} -> not handover.returning && at template ["spec", "nodeName"] == Null && not (any ignoresCordon (concatMap (`array` ["spec", "tolerations"]) [template, pod]))
      _ -> True
    ignoresCordon t = txt t ["effect"] `elem` ["", "NoSchedule"] && txt t ["key"] `elem` ["", "node.kubernetes.io/unschedulable"]

-- The kubelet omits subpaths from mount status. Bind the literal paths
-- to claims without publishing them in the lock. A subPathExpr can
-- expand differently on every replica.
mountPlan :: Value -> [(Text, Text)] -> Maybe Text
mountPlan pod claimed = do
  plan <- traverse perVolume claimed
  pure (T.pack (show (hash (bytes (sort plan)) :: Digest SHA256)))
  where
    perVolume (volume, name) = do
      let readOnly = any (\v -> txt v ["name"] == volume && at v ["persistentVolumeClaim", "readOnly"] == Bool True) (array pod ["spec", "volumes"])
          uses containers use = [(txt c ["name"], m) | c <- array pod ["spec", containers], m <- array c [use], txt m ["name"] == volume]
      guard (all (null . uses "ephemeralContainers") ["volumeMounts", "volumeDevices"])
      paths <- case (mounts pod volume, devices pod volume) of
        (required@(_ : _), []) -> toJSON . sort <$> traverse literal required
        ([], required@(_ : _)) -> pure (toJSON (sort required))
        _ -> Nothing
      initial <- sort <$> traverse literal (uses "initContainers" "volumeMounts")
      let initialDevices = sort [(c, txt d ["devicePath"]) | (c, d) <- uses "initContainers" "volumeDevices"]
      pure (name, readOnly, paths, initial, initialDevices)
    literal (container, m) = do
      guard (at m ["subPathExpr"] `elem` [Null, String ""])
      pure (container, txt m ["mountPath"], txt m ["subPath"], at m ["readOnly"] == Bool True)

-- Generic ephemeral volumes can create claims and legacy inline sources
-- can be translated to CSI. Do not assume either consumes zero slots.
knownVolumes :: Map Text Text -> [Key] -> Value -> Bool
knownVolumes drivers extra pod = all known (array pod ["spec", "volumes"])
  where
    known v | ephemeralCSI drivers pod v = True
    known (Object fields) = case K.keys (K.delete "name" fields) of
      [k] -> k `elem` (extra ++ ["persistentVolumeClaim", "configMap", "downwardAPI", "emptyDir", "image", "projected", "secret"])
      _ -> False
    known _ = False

-- An inline volume whose contents the worker provides anew. Admission
-- protects the mark that proves who added it, so a template cannot.
ephemeralCSI :: Map Text Text -> Value -> Value -> Bool
ephemeralCSI drivers pod v = case Map.lookup (txt v ["csi", "driver"]) drivers of
  Just mark | at v ["csi"] /= Null -> all (\k -> txt pod ["metadata", k, Key.fromText mark] /= "") ["labels", "annotations"]
  _ -> False

verifyTemplate :: Map Text Text -> Get -> Text -> Owner -> Value -> Text -> Maybe Value -> IO Value
verifyTemplate drivers get ns owner pod plan revision = case owner of
  VirtualMachine name uid -> verifyGuest name uid
  ReplicaSet name uid -> verifyManager "replicasets" name uid
  StatefulSet name uid _ -> verifyManager "statefulsets" name uid
  where
    verifyManager resource name uid = do
      manager <- maybe (readObject get ("/apis/apps/v1/namespaces/" <> ns <> "/" <> resource <> "/") name) pure revision
      let template = at manager ["spec", "template"]
          generated = case owner of
            StatefulSet _ _ podName ->
              [(v, v <> "-" <> podName) | c <- array manager ["spec", "volumeClaimTemplates"], let v = meta c "name"]
            _ -> []
          expected = generated ++ filter ((`notElem` map fst generated) . fst) (claims template)
          inRange = case (owner, at manager ["spec", "replicas"]) of
            (ReplicaSet {}, Number count) -> count > 0
            (StatefulSet _ _ podName, Number count) ->
              let start = case at manager ["spec", "ordinals", "start"] of
                    Number n -> n
                    _ -> 0
               in case T.stripPrefix (name <> "-") podName >>= readMaybe @Integer . T.unpack of
                    Just i -> podName == name <> "-" <> T.pack (show i) && fromInteger i >= start && fromInteger i < start + count
                    Nothing -> False
            _ -> False
      check
        ( meta manager "namespace" == ns
            && meta manager "name" == name
            && meta manager "uid" == uid
            && inRange
            && sort expected == sort (claims pod)
            && mountPlan template expected == Just plan
        )
        "Controller does not confirm PVC mounts"
      check (declaredSelector template pod == declaredSelector template template) "Unverified admitted PVC node selector"
      -- Destinations are sized from the admitted Pod.
      check (sameDemand template pod) "Unknown or changed PVC Pod requests"
      check (all (knownVolumes drivers []) [template, pod]) "Unsupported PVC workload volume source"
      pure template
    -- KubeVirt renders the next launcher from the VirtualMachine, so the
    -- launcher stands for its own template. The caller has checked that no
    -- change of the VirtualMachine awaits a restart. Hotplugged volumes
    -- attach through Pods of their own.
    verifyGuest name uid = do
      vm <- readObject get (kubevirt ns "virtualmachines") name
      let disk v
            | any (\k -> at v [k, "hotpluggable"] == Bool True) ["persistentVolumeClaim", "dataVolume"] = []
            | at v ["persistentVolumeClaim"] /= Null = [txt v ["persistentVolumeClaim", "claimName"]]
            | at v ["dataVolume"] /= Null = [txt v ["dataVolume", "name"]]
            | otherwise = []
          disks = concatMap disk (array vm ["spec", "template", "spec", "volumes"])
          -- KubeVirt keeps a persistent TPM and EFI variables in a claim of
          -- its own, which belongs to the VirtualMachine too.
          confirmed (volume, claim) = claim `elem` disks || volume == "vm-state"
      check (meta vm "namespace" == ns && meta vm "uid" == uid && all confirmed (claims pod) && all (`elem` map snd (claims pod)) disks) "VirtualMachine does not confirm the PVCs of its guest"
      check (knownVolumes drivers [] pod) "Unsupported PVC workload volume source"
      pure pod

boundCSI :: Get -> Text -> Text -> IO (Value, Value)
boundCSI get ns name = do
  check (validName ns) "Invalid PVC namespace"
  pvc <- readObject get ("/api/v1/namespaces/" <> ns <> "/persistentvolumeclaims/") name
  pv <- readObject get "/api/v1/persistentvolumes/" (txt pvc ["spec", "volumeName"])
  let ref = at pv ["spec", "claimRef"]
  check
    ( meta pvc "namespace" == ns
        && all ((== "Bound") . flip txt ["status", "phase"]) [pvc, pv]
        && txt ref ["namespace"] == ns
        && txt ref ["name"] == name
        && txt ref ["uid"] == meta pvc "uid"
        && txt pv ["spec", "csi", "driver"] /= ""
        && txt pv ["spec", "csi", "volumeHandle"] /= ""
    )
    ("Unverified CSI binding for " ++ T.unpack (ns <> "/" <> name))
  pure (pvc, pv)

-- The administrator vouches for portability of volumes of this class
-- and driver. Access modes alone cannot establish that property.
binding :: Get -> Map Text Text -> [Text] -> Text -> Text -> IO (Binding, Value)
binding get approved raw ns name = do
  (pvc, pv) <- boundCSI get ns name
  let className = txt pvc ["spec", "storageClassName"]
      reject why = fail (T.unpack (ns <> "/" <> name) ++ ": " ++ why)
      block = name `elem` raw
  driver <- maybe (reject "unapproved StorageClass") pure (Map.lookup className approved)
  unless
    ( all ((== if block then "Block" else "Filesystem") . flip txt ["spec", "volumeMode"]) [pvc, pv]
        && all ((/= "Pod") . flip txt ["kind"]) (array pvc ["metadata", "ownerReferences"])
    )
    (reject "unsupported volume mode or a claim that belongs to a Pod")
  unless
    -- Kubernetes keeps the condition Unused, true or false, on every claim.
    ( all ((== "Unused") . flip txt ["type"]) (array pvc ["status", "conditions"])
        && all ((== Null) . at pvc) [["status", "allocatedResourceStatuses"], ["status", "modifyVolumeStatus"]]
        && at pvc ["spec", "volumeAttributesClassName"] == at pvc ["status", "currentVolumeAttributesClassName"]
    )
    (transient ("Waiting for the storage operation on claim " ++ T.unpack (ns <> "/" <> name)))
  let csi = at pv ["spec", "csi"]
      handle = txt csi ["volumeHandle"]
      modes = array pvc ["spec", "accessModes"]
      single = [String "ReadWriteOnce", String "ReadWriteOncePod"]
      supported = single ++ [String "ReadWriteMany", String "ReadOnlyMany"]
  unless
    ( txt pv ["spec", "storageClassName"] == className
        && txt csi ["driver"] == driver
        && all ((== Null) . at pv) [["spec", "local"], ["spec", "hostPath"]]
        && not (null modes)
        && all (`elem` supported) modes
        && all (`elem` array pv ["spec", "accessModes"]) modes
    )
    (reject "unverified PV binding or CSI source")
  sc <- readObject get (storage <> "storageclasses/") className
  csiDriver <- readObject get (storage <> "csidrivers/") driver
  unless (txt sc ["provisioner"] == driver && String "Persistent" `elem` array csiDriver ["spec", "volumeLifecycleModes"]) (reject "wrong CSI provisioner or lifecycle")
  Bool attach <- pure (at csiDriver ["spec", "attachRequired"])
  let digest = T.pack (show (hash (T.encodeUtf8 handle) :: Digest SHA256))
      -- Kubernetes attaches a volume to a second worker while the first still
      -- has it if any mode of the PersistentVolume allows several.
      exclusive
        | block = attach && all (`elem` single) (array pv ["spec", "accessModes"])
        | otherwise = any (`elem` single) modes
  pure (Binding name (meta pvc "uid") (meta pv "name") (meta pv "uid") className (meta sc "uid") driver (meta csiDriver "uid") digest attach exclusive, at pv ["spec", "nodeAffinity"])

inventory :: Get -> Text -> Text -> IO [Value]
inventory get path kind = do
  result <- get path
  check (txt result ["kind"] == kind && at result ["metadata", "continue"] `elem` [Null, String ""]) "Incomplete storage inventory"
  case at result ["items"] of
    Array xs -> pure (toList xs)
    _ -> fail "Missing storage inventory"

-- A second consumer may prevent the detach that must finish before
-- the next eviction, even for a multi-node volume.
checkConsumers :: Get -> Value -> NonEmpty Binding -> IO ()
checkConsumers get pod volumes = do
  let exclusive = [b.claim | b <- toList volumes, b.exclusive]
      attachedHere = [b.claim | b <- toList volumes, b.attach]
      ns = meta pod "namespace"
  unless (null exclusive && null attachedHere) $ do
    pods <- inventory get ("/api/v1/namespaces/" <> ns <> "/pods") "PodList"
    let conflict p (_, name) = name `elem` exclusive || (name `elem` attachedHere && txt p ["spec", "nodeName"] == txt pod ["spec", "nodeName"])
        other p = meta p "uid" /= meta pod "uid" && txt p ["status", "phase"] `notElem` ["Failed", "Succeeded"] && any (conflict p) (claims p)
    check (not (any other pods)) "Another Pod prevents PVC handover"

attached :: [Value] -> Text -> Binding -> Bool
attached attachments node b =
  let relevant = filter ((== b.pv) . flip txt ["spec", "source", "persistentVolumeName"]) attachments
      healthy a =
        alive a
          && txt a ["spec", "attacher"] == b.driver
          && at a ["status", "attached"] == Bool True
          && all ((== Null) . at a) [["status", "attachError"], ["status", "detachError"]]
      nodes = map (flip txt ["spec", "nodeName"]) relevant
   in if b.attach then all healthy relevant && (if b.exclusive then nodes == [node] else node `elem` nodes) else null relevant

ready :: Value -> Bool
ready v = [txt c ["status"] | c <- array v ["status", "conditions"], txt c ["type"] == "Ready"] == ["True"]

-- Evaluate only positive topology constraints. Other placement restrictions
-- must have been resolved by the caller or excluded before eviction.
fits :: Value -> Value -> Bool
fits _ Null = True
fits node affinity = any term (array affinity ["required", "nodeSelectorTerms"])
  where
    term t =
      let expressions = array t ["matchExpressions"]
       in not (null expressions) && at t ["matchFields"] == Null && all matches expressions
    matches e =
      let label = at node ["metadata", "labels", Key.fromText (txt e ["key"])]
       in txt e ["operator"] == "In" && label /= Null && label `elem` array e ["values"]

-- A scheduled Pod reserves a slot before a VolumeAttachment exists.
-- Read this inventory only for drivers advertising a finite limit.
assignedVolumes :: Map Text Text -> Get -> Text -> IO [(Text, Text)]
assignedVolumes drivers get node = do
  pods <- filter ((`notElem` ["Failed", "Succeeded"]) . flip txt ["status", "phase"]) <$> inventory get ("/api/v1/pods?fieldSelector=spec.nodeName%3D" <> node) "PodList"
  let known p = txt p ["spec", "nodeName"] == node && knownVolumes drivers ["hostPath", "nfs"] p
      requests = Set.fromList [(meta p "namespace", name) | p <- pods, (_, name) <- claims p]
      resolve (ns, name) = do
        (_, pv) <- boundCSI get ns name
        pure (txt pv ["spec", "csi", "driver"], meta pv "name")
  check (all known pods) "Unverified assigned PVCs"
  traverse resolve (Set.toList requests)

-- Other claims already placed on this worker in the same proposed move.
type Reservations = Map Text [(Text, Text)]

eligible :: Reservations -> Map Text Text -> Get -> Value -> NonEmpty (Binding, Value) -> [Value] -> (Text, Text) -> IO Bool
eligible pending inlineDrivers get wanted volumes attachments (name, uid) = do
  node <- readObject get "/api/v1/nodes/" name
  let selected = case wanted of
        Null -> True
        Object labels -> all (\(k, v) -> at node ["metadata", "labels", k] == v) (K.toList labels)
        _ -> False
      viable =
        meta node "uid" == uid
          && ready node
          && at node ["spec", "taints"] == Null
          && at node ["spec", "unschedulable"] /= Bool True
          && selected
          && all (fits node . snd) volumes
  if not viable
    then pure False
    else do
      csi <- readObject get (storage <> "csinodes/") name
      let owns r = txt r ["kind"] == "Node" && txt r ["name"] == name && txt r ["uid"] == uid
          drivers = nub [b.driver | (b, _) <- toList volumes]
          registration driver = case filter ((== driver) . flip txt ["name"]) (array csi ["spec", "drivers"]) of
            [d] | txt d ["nodeID"] /= "" -> Just (driver, at d ["allocatable", "count"])
            _ -> Nothing
          within assigned (driver, Number n) =
            let active = [txt a ["spec", "source", "persistentVolumeName"] | a <- attachments, txt a ["spec", "attacher"] == driver, txt a ["spec", "nodeName"] == name]
                reserved = [pv | (d, pv) <- assigned ++ Map.findWithDefault [] name pending, d == driver]
                needed = [b | (b, _) <- toList volumes, b.driver == driver]
                total = Set.fromList (active ++ reserved ++ map (.pv) needed)
             in all (.attach) needed && Set.notMember "" total && fromIntegral (Set.size total) <= n
          within _ (_, Null) = True
          within _ _ = False
      case traverse registration drivers of
        Just limits
          | any owns (array csi ["metadata", "ownerReferences"]) ->
              if all ((== Null) . snd) limits
                then pure True
                else do
                  assigned <- tryJust (guard . isUserError) (assignedVolumes inlineDrivers get name)
                  pure (either (const False) (\xs -> all (within xs) limits) assigned)
        _ -> pure False

preflight :: Get -> Handover -> Value -> Destinations -> IO (Maybe Evidence)
preflight get handover pod candidates =
  fmap (\(evidence, _, _) -> evidence) <$> reserve get handover pod candidates Map.empty

reserve :: Get -> Handover -> Value -> Destinations -> Reservations -> IO (Maybe (Evidence, Text, Reservations))
reserve get handover pod candidates pending = do
  check (case at pod ["spec", "volumes"] of Null -> True; Array _ -> True; _ -> False) "Invalid Pod volumes"
  case NE.nonEmpty (nub (map snd (claims pod))) of
    Nothing -> pure Nothing
    Just names -> do
      let ns = meta pod "namespace"
          source = txt pod ["spec", "nodeName"]
          called = T.unpack (ns <> "/" <> meta pod "name")
      check (not (Map.null handover.approved)) (called ++ ": storageClasses approves no class for its volumes")
      check (validName ns && validName source && alive pod) "Invalid PVC consumer"
      owner <- ownerOf get pod >>= maybe (fail "Unsupported PVC owner") pure
      plan <- maybe (fail (called ++ ": unsupported PVC mount or subPathExpr")) pure (mountPlan pod (claims pod))
      template <- verifyTemplate handover.inline get ns owner pod plan Nothing
      volumes <- traverse (binding get handover.approved (rawClaims pod) ns) names
      let bindings = fmap fst volumes
      checkRaw handover owner template pod (toList bindings)
      checkConsumers get pod bindings
      attachments <- inventory get (storage <> "volumeattachments") "VolumeAttachmentList"
      unless (all (attached attachments source) bindings) (transient ("Waiting for the volumes of " ++ called ++ " to be attached to their worker alone"))
      let wanted = case at template ["spec", "nodeSelector"] of
            Object labels -> Object (K.union labels handover.selector)
            _ -> Object handover.selector
          elsewhere = if handover.returning then candidates else Map.delete source candidates
          firstEligible worker others = do
            ok <- eligible pending handover.inline get wanted volumes attachments worker
            if ok then pure (fst worker) else others
      chosen <- foldr firstEligible (fail "No eligible worker for all PVCs") (Map.toList elsewhere)
      let added = [(b.driver, b.pv) | b <- toList bindings]
      pure (Just (Evidence ns (meta pod "uid") source owner bindings plan, chosen, Map.insertWith (++) chosen added pending))

-- The kubelet reports mounts but no devices. It starts a container only once
-- the Pod's devices are mapped.
mounted :: Value -> (Text, Text) -> Bool
mounted pod (volume, _) = not (null required && null raw) && all (`elem` observed) required && all ((`elem` map (flip txt ["name"]) running) . fst) raw
  where
    raw = devices pod volume
    running = [c | c <- array pod ["status", "containerStatuses"], at c ["ready"] == Bool True, Object _ <- [at c ["state", "running"]]]
    required = [(c, txt m ["mountPath"], at m ["readOnly"] == Bool True) | (c, m) <- mounts pod volume]
    observed =
      [ (txt c ["name"], txt m ["mountPath"], at m ["readOnly"] == Bool True)
      | c <- running,
        m <- array c ["volumeMounts"],
        txt m ["name"] == volume,
        txt m ["mountPath"] /= ""
      ]

-- A drain can supply the ReplicaSet that it verified as a revision of
-- the same Deployment. Verify that very template against the original
-- mounts and the new Pod, including the identity of its controller.
replacement :: Map Text Text -> Get -> Evidence -> Value -> Destinations -> Maybe Value -> IO Bool
replacement drivers get proof pod current revision
  | not (alive pod && ready pod && txt pod ["status", "phase"] == "Running") = pure False
  | meta pod "namespace" /= proof.namespace || meta pod "uid" == proof.sourceUID = pure False
  | sort (nub (map snd uses)) /= sort (map (.claim) bindings) = pure False
  | mountPlan pod uses /= Just proof.mountHash || not (all (mounted pod) uses) = pure False
  | Just uid <- Map.lookup node current = do
      owner <- ownerOf get pod
      let matches candidate = case (proof.owner, candidate, revision) of
            (ReplicaSet {}, ReplicaSet {}, Just _) -> True
            _ -> candidate == proof.owner
      case owner of
        Just candidate | matches candidate -> do
          _ <- verifyTemplate drivers get proof.namespace candidate pod proof.mountHash revision
          let approved = Map.fromList [(b.storageClass, b.driver) | b <- bindings]
          volumes <- traverse (binding get approved (rawClaims pod) proof.namespace . (.claim)) proof.bindings
          check (fmap fst volumes == proof.bindings) "PVC, PV or CSI identity changed during eviction"
          attachments <- inventory get (storage <> "volumeattachments") "VolumeAttachmentList"
          valid <- eligible Map.empty drivers get (at pod ["spec", "nodeSelector"]) volumes attachments (node, uid)
          let leftSource a = node == proof.sourceNode || txt a ["spec", "nodeName"] /= proof.sourceNode || txt a ["spec", "source", "persistentVolumeName"] `notElem` map (.pv) bindings
          pure (valid && all (attached attachments node) bindings && all leftSource attachments)
        _ -> pure False
  | otherwise = pure False
  where
    node = txt pod ["spec", "nodeName"]
    uses = claims pod
    bindings = toList proof.bindings
