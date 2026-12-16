{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- What admission enforces for Pod user namespaces, and proof that every
-- API server does so. Bootstrap owns the policy and its parameters.
module Isolation (Policy (..), Phase (..), Standing (..), readPolicy, policyPath, statusPath, standing, excepted, exempt, injected, verifyServers, completed, preview, isolatedSpec) where

import API
import Control.Monad (forM_, unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.Foldable (toList)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time
import IDR.Kubernetes.Client qualified as Kube
import Network.Socket qualified as N
import Protocol

data Phase = Off | Preparing | Enforced deriving (Eq, Show)

data Policy = Policy
  { live :: Value,
    revision, digest :: Text,
    phase :: Phase,
    exempted, revoked :: Map Text [Text],
    -- API group, resource and kind
    owners :: Map Text [(Text, Text, Text)]
  }

policyPath, statusPath :: Text
policyPath = "/api/v1/namespaces/kube-system/configmaps/idr-pod-isolation"
statusPath = policyPath <> "-status"

-- Without the parameters, this cluster never had Pod isolation.
readPolicy :: Server -> IO (Maybe Policy)
readPolicy cfg = do
  (code, v) <- api cfg "GET" policyPath Null
  if code == 404 && txt v ["details", "name"] == "idr-pod-isolation"
    then pure Nothing
    else do
      check (code == 200 && alive v && value v "version" == "1") ("Cannot read the Pod isolation policy: HTTP " ++ show code)
      current <- case value v "phase" of
        "off" -> pure Off
        "preparing" -> pure Preparing
        "enforced" -> pure Enforced
        _ -> fail "Unknown Pod isolation phase"
      let entries prefix = case at v ["data"] of
            Object o -> Map.fromList [(ns, T.splitOn "," s) | (k, String s) <- K.toList o, Just ns <- [T.stripPrefix prefix (Key.toText k)]]
            _ -> Map.empty
          triple s = case T.splitOn "/" s of
            [group, resource, kind'] -> Just (group, resource, kind')
            _ -> Nothing
      pure (Just (Policy v (value v "revision") (value v "policy") current (entries "exempt.") (entries "revoked.") (Map.map (mapMaybe triple) (entries "owners."))))
  where
    value v k = txt v ["data", k]

data Standing
  = -- Runs isolated, or admission leaves it alone.
    Settled
  | Exempt
  | -- Shares the worker's user namespace although its exception is gone.
    Withdrawn
  | -- Predates enforcement. Also a Pod of a Job that lost its exception:
    -- an eviction would repeat the work, so it finishes where it is.
    Legacy
  deriving (Eq, Show)

standing :: Policy -> Value -> Standing
standing policy pod
  | isolatedSpec pod || txt pod ["status", "phase"] `elem` ["Succeeded", "Failed"] || mirror = Settled
  | exempt policy pod || (excepted policy pod && granted) = Exempt
  | job = Legacy
  | covered policy.revoked pod || (excepted policy pod && policy.phase == Enforced) = Withdrawn
  | otherwise = Legacy
  where
    mirror = at pod ["metadata", "annotations", "kubernetes.io/config.mirror"] /= Null
    kind = if txt pod ["metadata", "labels", "kubevirt.io"] == "virt-launcher" then "launchers." else "hotplug."
    granted = txt policy.live ["data", kind <> Key.fromText (meta pod "namespace")] /= ""
    job = case at pod ["metadata", "ownerReferences"] of
      Array owners -> any (\o -> at o ["controller"] == Bool True && txt o ["apiVersion"] == "batch/v1" && txt o ["kind"] == "Job") owners
      _ -> False

-- Admission let this Pod of KubeVirt's controller, a launcher or a volume
-- attachment, share the worker's users. It protects the record, which names
-- the policy object.
excepted :: Policy -> Value -> Bool
excepted policy pod = meta policy.live "uid" /= "" && txt pod ["metadata", "annotations", "idr.io/isolation-exception"] == meta policy.live "uid"

isolatedSpec :: Value -> Bool
isolatedSpec pod = at pod ["spec", "hostUsers"] == Bool False

exempt :: Policy -> Value -> Bool
exempt policy = covered policy.exempted

covered :: Map Text [Text] -> Value -> Bool
covered entries pod = any (\names -> names == ["*"] || account `elem` names) (Map.lookup (meta pod "namespace") entries)
  where
    account = case txt pod ["spec", "serviceAccountName"] of
      "" -> "default"
      name -> name

-- Admission adds labels in the suffix reserved for trusted inventory. The
-- live Pod shows those that applied to it. Its successor additionally gets
-- the one for isolated workers once enforcement is active, unless it shares
-- the worker's users by an exception, as a guest's launcher. Any other
-- difference from the template stays visible to the caller.
injected :: Maybe Policy -> Value -> Value -> Object
injected policy pod template = K.union enforced observed
  where
    enforced = case policy of
      Just p | p.phase == Enforced && not (exempt p pod || excepted p pod) -> K.singleton (Key.fromText (capabilityLabel userNamespaces)) (String "v1")
      _ -> K.empty
    observed = case at pod ["spec", "nodeSelector"] of
      Object labels -> K.filterWithKey (\k _ -> protectedPrefix `T.isPrefixOf` Key.toText k && at template ["spec", "nodeSelector", k] == Null) labels
      _ -> K.empty

-- The template as the controller completes it. A StatefulSet adds a volume
-- for each claim template, which its containers already mount.
completed :: Value -> Value
completed manager = case (at manager ["spec", "volumeClaimTemplates"], at manager ["spec", "template"]) of
  (Array claims, Object template)
    | Object spec <- at manager ["spec", "template", "spec"] ->
        let names = [meta c "name" | c <- toList claims]
            declared = case K.lookup "volumes" spec of
              Just (Array vs) -> [v | v <- toList vs, txt v ["name"] `notElem` names]
              _ -> []
            added = [object ["name" .= n, "persistentVolumeClaim" .= object ["claimName" .= (n <> "-idr-preview")]] | n <- names]
         in Object (K.insert "spec" (Object (K.insert "volumes" (toJSON (declared ++ added)) spec)) template)
  (_, template) -> template

-- The Pod as admission would store it, or the reason for refusing it. The
-- eviction makes room in a full quota, so assume the policy's effect then.
preview :: Server -> Maybe Policy -> Value -> Value -> IO (Either Text Value)
preview cfg policy source template = do
  let ns = meta source "namespace"
      metadata = K.filterWithKey (\k _ -> k `elem` ["labels", "annotations"]) (fields (at template ["metadata"]))
      pod = object ["apiVersion" .= String "v1", "kind" .= String "Pod", "metadata" .= Object (K.insert "generateName" "idr-preview-" metadata), "spec" .= Object (K.delete "nodeName" (fields (at template ["spec"])))]
  (code, v) <- api cfg "POST" ("/api/v1/namespaces/" <> ns <> "/pods?dryRun=All") pod
  if
    | code == 201 -> pure (Right v)
    | code == 403 && "exceeded quota" `T.isInfixOf` txt v ["message"] -> pure (Right (assumed ns))
    | code `elem` [400, 403, 422] -> pure (Left (T.take 400 (txt v ["message"])))
    | otherwise -> fail ("Cannot preview a Pod in " ++ T.unpack ns ++ ": HTTP " ++ show code)
  where
    fields (Object o) = o
    fields _ = K.empty
    enforced = any (\p -> p.phase == Enforced && not (exempt p source)) policy
    assumed ns =
      let spec = fields (at template ["spec"])
          selector = K.union (fields (maybe Null id (K.lookup "nodeSelector" spec))) (injected policy source template)
          isolation = if enforced then K.insertWith (\_ old -> old) "hostUsers" (Bool False) else id
       in object ["metadata" .= Object (K.insert "namespace" (String ns) (fields (at template ["metadata"]))), "spec" .= Object (isolation (K.insert "nodeSelector" (Object selector) spec))]

-- Ask each server by address. The addresses have to account for every
-- server that currently renews its identity, so that an unreachable or
-- unknown one cannot go unnoticed.
verifyServers :: Server -> Policy -> IO Int
verifyServers cfg policy = do
  addresses <- case cfg.apiServers of
    [] -> nub . map (N.addrAddress) <$> N.getAddrInfo (Just N.defaultHints {N.addrSocketType = N.Stream}) (Just cfg.apiHost) (Just (show cfg.apiPort)) >>= mapM numeric
    xs -> pure xs
  leases <- get cfg "/apis/coordination.k8s.io/v1/namespaces/kube-system/leases?labelSelector=apiserver.kubernetes.io%2Fidentity%3Dkube-apiserver" >>= items "LeaseList"
  now <- getCurrentTime
  let serving l = case fromJSON (at l ["spec", "renewTime"]) of
        Success renewed -> diffUTCTime now renewed < 60
        _ -> True
      expected = length (filter serving leases)
  check (expected > 0) "No API server reports its identity"
  check (length addresses >= expected) ("Found " ++ show (length addresses) ++ " API addresses for " ++ show expected ++ " serving API servers")
  forM_ addresses $ \address -> through address >>= \server -> verifyServer server (T.pack address)
  pure (length addresses)
  where
    numeric a = do
      (Just host, _) <- N.getNameInfo [N.NI_NUMERICHOST] True False a
      pure host
    -- Connect to this address, and verify the name of all API servers.
    through address = do
      let url = "https://" <> bracketed (T.pack address) <> ":" <> T.pack (show cfg.apiPort)
      client <- Kube.newClient (cfg.endpoint) {Kube.server = url, Kube.tlsServerName = Just (T.pack cfg.apiName)}
      pure cfg {kube = client}
    bracketed a = if T.any (== ':') a then "[" <> a <> "]" else a
    verifyServer server address = do
      let root = "/namespaces/idr-isolation/"
          enforced = policy.phase == Enforced
          seen = T.unwords ["validation=" <> policy.digest, "revision=" <> policy.revision, "phase=" <> phaseName policy.phase]
          expect what path body wanted = do
            (_, reply) <- api server "POST" (path <> "?dryRun=All") body
            unless (wanted `T.isInfixOf` txt reply ["message"]) $
              fail ("API server " ++ T.unpack address ++ " does not apply the current Pod isolation to " ++ what ++ ": " ++ T.unpack (T.take 300 (txt reply ["message"])))
          pods = "/api/v1" <> root <> "pods"
          deployments = "/apis/apps/v1" <> root <> "deployments"
          rejected path = "requires " <> path <> "hostUsers to be false or omitted"
      expect "new Pods" pods (probePod Null) (T.unwords [seen, "mutation=" <> policy.digest, "hostUsers=" <> if enforced then "false" else "omitted", "selected=" <> if enforced then "true" else "false"])
      expect "workload templates" deployments (probeDeployment Null) seen
      expect "CronJobs" ("/apis/batch/v1" <> root <> "cronjobs") probeCronJob seen
      -- The reports prove what is loaded. The refusals prove its effect.
      unless (not enforced) $ do
        expect "Pods that ask for the worker's users" pods (probePod (Bool True)) (rejected "spec.")
        expect "templates that ask for the worker's users" deployments (probeDeployment (Bool True)) (rejected "spec.template.spec.")

phaseName :: Phase -> Text
phaseName = \case
  Off -> "off"
  Preparing -> "preparing"
  Enforced -> "enforced"

probeMetadata :: Value
probeMetadata = object ["name" .= String "idr-isolation-probe", "namespace" .= String "idr-isolation", "annotations" .= object ["idr.io/isolation-policy" .= String "none"]]

probeSpec :: Value -> Object
probeSpec users =
  K.fromList $
    [ "serviceAccountName" .= String "probe",
      "securityContext" .= object ["runAsNonRoot" .= True, "runAsUser" .= Number 1000, "seccompProfile" .= object ["type" .= String "RuntimeDefault"]],
      "containers" .= [object ["name" .= String "probe", "image" .= String "probe.invalid/none", "securityContext" .= object ["allowPrivilegeEscalation" .= False, "capabilities" .= object ["drop" .= [String "ALL"]]]]]
    ]
      ++ ["hostUsers" .= users | users /= Null]

probePod, probeDeployment :: Value -> Value
probePod users = object ["apiVersion" .= String "v1", "kind" .= String "Pod", "metadata" .= probeMetadata, "spec" .= Object (probeSpec users)]
probeDeployment users =
  object
    [ "apiVersion" .= String "apps/v1",
      "kind" .= String "Deployment",
      "metadata" .= probeMetadata,
      "spec" .= object ["selector" .= object ["matchLabels" .= labels], "template" .= object ["metadata" .= object ["labels" .= labels], "spec" .= Object (probeSpec users)]]
    ]
  where
    labels = object ["app" .= String "idr-isolation-probe"]

probeCronJob :: Value
probeCronJob =
  object
    [ "apiVersion" .= String "batch/v1",
      "kind" .= String "CronJob",
      "metadata" .= probeMetadata,
      "spec" .= object ["schedule" .= String "0 0 1 1 *", "jobTemplate" .= object ["spec" .= object ["template" .= object ["spec" .= Object (K.insert "restartPolicy" "Never" (probeSpec Null))]]]]
    ]
