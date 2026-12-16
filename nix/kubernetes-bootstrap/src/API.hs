{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

module API where

import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Decision (Class, Kind (..), Verdict (..))
import Decision qualified as D
import Election
import IDR.Common.Log (logLine)
import IDR.Common.Process (filterBytes)
import MAlonzo.Code.Foreign qualified as Kernel
import Plan
import Reader
import Report (Operation (..), Report, count)
import System.Exit (ExitCode (..))

data API = API FilePath Election (Maybe Reader) Report

kubectl :: (Operation -> IO ()) -> FilePath -> [String] -> B.ByteString -> IO (ExitCode, B.ByteString, B.ByteString)
kubectl note config args input = do
  note Kubectl
  filterBytes "kubectl" (["--kubeconfig", config, "--request-timeout=8s"] ++ args) input

-- No credentials in argv or manifests. Never retry a mutation directly.
-- Read back its identity and version under a current lease first.
call :: API -> String -> [String] -> Value -> IO Value
call api@(API config election _ report) verb flags doc = do
  leader <- held election
  unless leader (again "Lost the bootstrap declaration or lease")
  let args = [verb, "-o", "json", "-f", "-"] ++ flags
  (code, out, err) <- kubectl (count report) config args (BL.toStrict (encode doc))
  let message = verb ++ " " ++ T.unpack (identity doc) ++ ": " ++ B.unpack err
      stored = "--dry-run=client" `notElem` flags
  case code of
    ExitSuccess -> do
      when stored (count report Written)
      either fail pure (eitherDecodeStrict' out) >>= checked stored doc
    _
      -- A failed JSON Patch test returns 422, just like a malformed patch.
      -- Only retry a transfer after confirming a new version of the same UID.
      | verb == "patch" && "The request is invalid" `B.isInfixOf` err -> do
          latest <- get api doc
          case latest of
            Just v | uid v == uid doc && version v /= version doc -> again ("Concurrent update during ownership transfer of " ++ T.unpack (identity doc))
            _ -> fail message
      | otherwise -> rejected message err

-- A refusal is final. Anything else may pass, as do the lock under which the
-- drain controller replaces a Pod, the wait for the default ServiceAccount of
-- a new namespace, and the refusal of privileged containers by an API server
-- that the same deployment has yet to restart with allow-privileged.
rejected :: String -> B.ByteString -> IO a
rejected message err
  | any (`B.isInfixOf` err) ["locked while one of its Pods is replaced", "serviceaccount \"default\" not found", "disallowed by cluster policy"] = again message
  | any (`B.isInfixOf` err) ["(Forbidden)", "denied the request", "(BadRequest)", "conflict with ", "conflicts with ", "strict decoding error", " is invalid"] = fail message
  | otherwise = again message

checked :: Bool -> Value -> Value -> IO Value
checked stored doc v = do
  let live = uid v /= "" && version v /= "" && field (meta v) "deletionTimestamp" == Null
  unless (text v ["apiVersion"] == text doc ["apiVersion"] && identity v == identity doc && (live || not stored)) (fail ("Missing, terminating or unexpected object " ++ T.unpack (identity doc)))
  pure v

get :: API -> Value -> IO (Maybe Value)
get api doc = fetch api doc >>= traverse (checked True doc)

-- A deleted object can wait for its finalizers before it is created again.
settled :: API -> Value -> IO (Maybe Value)
settled api doc = do
  live <- fetch api doc
  when (maybe False terminating live) (again ("Waiting for deletion of " ++ T.unpack (identity doc)))
  traverse (checked True doc) live

terminating :: Value -> Bool
terminating v = field (meta v) "deletionTimestamp" /= Null

-- Read without the checks of a managed object, to see a pending deletion.
observe :: FilePath -> Maybe Reader -> Value -> IO (Maybe Value)
observe = observeWith (const (pure ()))

fetch :: API -> Value -> IO (Maybe Value)
fetch (API config _ reader report) = observeWith (count report) config reader

observeWith :: (Operation -> IO ()) -> FilePath -> Maybe Reader -> Value -> IO (Maybe Value)
observeWith note config reader doc = consult (note Get) reader doc $ do
  (code, out, err) <- kubectl note config ["get", "-o", "json", "-f", "-", "--ignore-not-found", "--show-managed-fields"] (BL.toStrict (encode doc))
  case code of
    ExitSuccess | B.null out -> pure Nothing
    ExitSuccess -> do
      reply <- either fail pure (eitherDecodeStrict' out)
      -- kubectl treats stdin as a stream even for a single GET.
      case fromJSON (field reply "items") of
        _ | kind reply /= "List" -> pure (Just reply)
        Success [] -> pure Nothing
        Success [item] -> pure (Just item)
        _ -> fail "Expected a single Kubernetes object or an empty List"
    _ -> rejected ("get " ++ T.unpack (identity doc) ++ ": " ++ B.unpack err) err

condition :: Value -> Value -> Value
condition live doc = set "metadata" (set "uid" (String (uid live)) (set "resourceVersion" (String (version live)) (meta doc))) doc

write :: API -> Maybe Value -> Value -> IO Value
write api prior doc = do
  let (verb, target) = case prior of
        Nothing -> ("create", doc)
        Just live -> ("replace", condition live doc)
  call api verb [] target

-- Only a POST carrying this reservation can be recovered after a lost
-- reply. With a pin, even an identical replacement is foreign.
owned :: Text -> Maybe Text -> Value -> Value -> IO ()
owned token pinned doc live = do
  let matches = text (meta live) ["annotations", "idr.io/bootstrap"] == token && maybe True (== uid live) pinned
      valid = case kind doc of
        "ConfigMap" | doc == drainLock -> text live ["data", "version"] == "1" && field live "immutable" /= Bool True
        "Namespace" -> text live ["status", "phase"] == "Active" && text (meta doc) ["annotations", "idr.io/namespace-owner"] == text (meta live) ["annotations", "idr.io/namespace-owner"]
        "ConfigMap" -> field live "immutable" == Bool True && field live "data" == field doc "data" && field live "binaryData" == Null
        _ -> True
  unless (matches && valid) (fail (T.unpack (identity doc) ++ " exists and is not the one that bootstrap created"))

-- A unique object holds what nothing can rebuild. Its absence is a loss
-- that must not pass for a new cluster.
createOnce :: API -> IO Bool -> Text -> Bool -> Maybe Text -> Value -> IO Text
createOnce api@(API _ election _ _) current token unique pinned doc = do
  prior <- get api doc
  live <- case prior of
    Just found -> pure found
    Nothing -> do
      reserved <- current
      leader <- held election
      unless (Kernel.mayCreate reserved leader (isJust pinned) unique) $
        if unique && isJust pinned
          then fail ("Missing initialized " ++ T.unpack (identity doc) ++ ". Restore from backup.")
          else again "Lost bootstrap ownership"
      write api Nothing (annotate "idr.io/bootstrap" token doc)
  owned token (if unique then pinned else Nothing) doc live
  pure (uid live)

-- An object can move between grants, waves and inventories.
claimed :: Text -> Value -> Bool
claimed token v = any (\k -> text (meta v) ["annotations", k] == token) ["idr.io/bootstrap", "idr.io/infrastructure"]

-- Kubernetes never changes the role of a binding, so such a binding is
-- replaced.
rebound :: Value -> Value -> Bool
rebound doc live = "rbac.authorization.k8s.io/" `T.isPrefixOf` text doc ["apiVersion"] && kind doc `elem` ["RoleBinding", "ClusterRoleBinding"] && any (\k -> text doc ["roleRef", k] /= text live ["roleRef", k]) ["kind", "name"]

unbind :: API -> IO Bool -> Value -> Value -> IO ()
unbind api current doc live = do
  logLine ("Replacing " ++ T.unpack (identity doc) ++ ", whose role changes")
  discard api current "Background" (T.toLower (kind doc) <> "s") doc live

-- Only a POST needs a receipt while its new UID is not yet recorded.
-- Applying an existing object must not put the live receipt on a copy
-- that an operator could use to replace it during this same run.
creation :: Text -> Maybe Value -> Value -> Value
creation receipt prior doc = case prior of
  Just v | text (meta v) ["annotations", "idr.io/bootstrap-attempt"] /= receipt -> doc
  _ -> annotate "idr.io/bootstrap-attempt" receipt doc

-- Check the UID before replacing a binding, including a change of role
-- that needs a delete and a fresh create.
grant :: API -> IO Bool -> Text -> Text -> (Value -> IO Bool) -> Value -> IO Text
grant api current token attempt installed doc = do
  prior <- settled api doc
  forM_ prior $ \v -> do
    known <- installed v
    unless (known || claimed token v) (owned token Nothing doc v)
  valid <- current
  unless valid (again "Bootstrap attempt changed")
  kept <- case prior of
    Just v | rebound doc v -> Nothing <$ unbind api current doc v
    _ -> pure prior
  live <- write api kept (creation attempt kept (annotate "idr.io/bootstrap" token doc))
  owned token (uid <$> kept) doc live
  pure (uid live)

-- The first write must be a create-only POST. As in the state publisher,
-- transfer just our initial Update entry to Apply before changing fields.
-- Fields that the declaration leaves out stay with whoever set them.
provision :: API -> IO Bool -> Text -> Text -> (Value -> IO Bool) -> Value -> IO Text
provision api@(API _ election reader report) current token attempt installed doc = do
  let owner = "idr.io/infrastructure"
      desired prior = creation attempt prior (annotate owner token doc)
      manager = "idr-infrastructure"
      flag = "--field-manager=" ++ T.unpack manager
      stillOurs = do
        leader <- held election
        if leader then current else pure False
      send verb flags body = do
        ok <- current
        unless ok (again "Bootstrap attempt changed")
        call api verb flags body
      check v = do
        known <- installed v
        unless ((known || claimed token v) && field (meta v) "ownerReferences" == Null) $
          fail (T.unpack (identity doc) ++ " exists and bootstrap did not install it")
      transfer v = do
        let entries = case field (meta v) "managedFields" of
              Array xs -> zip [0 :: Int ..] (toList xs)
              _ -> []
            mine = [(i, text e ["operation"]) | (i, e) <- entries, text e ["manager"] == manager, text e ["subresource"] == ""]
        case mine of
          [(index, "Update")] -> do
            let patch op path value = object ["op" .= String op, "path" .= String path, "value" .= String value]
                body = [patch "test" "/metadata/uid" (uid v), patch "test" "/metadata/resourceVersion" (version v), patch "replace" ("/metadata/managedFields/" <> T.pack (show index) <> "/operation") "Apply"]
            send "patch" ["--type=json", "-p", T.unpack (encodeText body)] (condition v doc)
          _ -> pure v
  live <- retryWhile report stillOurs $ do
    prior <- settled api doc
    case prior of
      Nothing -> do
        -- Catch kubectl defaulting or dropping a namespace before POST.
        known <- scoped reader doc
        unless known (void (call api "create" ["--dry-run=client"] doc))
        send "create" [flag] (desired Nothing)
      Just v -> do
        check v
        if rebound doc v
          then unbind api current doc v >> send "create" [flag] (desired Nothing)
          else do
            updated <- transfer v
            send "apply" ["--server-side", "--force-conflicts", flag] (condition updated (desired (Just updated)))
  let ready v = case (text doc ["apiVersion"], kind doc) of
        ("v1", "Namespace") -> text v ["status", "phase"] == "Active"
        ("apiextensions.k8s.io/v1", "CustomResourceDefinition") -> case field (field v "status") "conditions" of
          Array xs -> any (\c -> text c ["type"] == "Established" && text c ["status"] == "True") xs
          _ -> False
        _ -> True
  unless (ready live) $ retryWhile report stillOurs $ do
    found <- get api doc >>= maybe (fail "Infrastructure disappeared") pure
    unless (uid found == uid live) (again ("Replaced while waiting for " ++ T.unpack (identity doc)))
    unless (ready found) (again ("Waiting for " ++ T.unpack (identity doc)))
  pure (uid live)

-- An exception can go in the same declaration as the template that needed
-- it. Until that template is applied, its Pods have to remain creatable.
data Exceptions = Widened | Final deriving (Eq)

-- The phase and the withdrawn exceptions depend on the live cluster. Only
-- this service sets them, apart from the rollout controller's single step
-- from preparing to enforced. Without a declaration, admission returns to
-- what Kubernetes does on its own and the rollout stops.
-- Returns the UID, and whether exceptions remain to be withdrawn.
isolate :: API -> IO Bool -> Text -> Bool -> Exceptions -> Maybe Isolation -> IO (Text, Bool)
isolate api current token fresh exceptions declared = do
  prior <- get api isolationParameters
  let annotated = annotate "idr.io/bootstrap" token
      live = maybe Null (`field` "data") prior
      phase = text live ["phase"]
  forM_ prior $ \v ->
    unless (text (meta v) ["annotations", "idr.io/bootstrap"] == token) (fail "Foreign Pod isolation parameters")
  desired <- case declared of
    Nothing -> pure (set "data" (object ["version" .= String "1", "rollout" .= String "staged", "policy" .= text live ["policy"], "revision" .= String "off", "phase" .= String "off"]) isolationParameters)
    Just i -> do
      occupied <- if fresh && prior == Nothing then anyPods api else pure True
      let target = field i.params "data"
          values = if phase == "enforced" && exceptions == Widened && text target ["rollout"] /= "off" then widen live target else target
          start = Kernel.enforce (text values ["rollout"] == "immediate") (not occupied) (prior == Nothing) (phase == "enforced")
          withdrawn = if phase == "enforced" then revoked live values else []
          additions = ("phase" .= (if start then "enforced" else "preparing" :: Text)) : withdrawn
          off = text values ["rollout"] == "off"
      pure (set "data" (foldr (\(k, v) -> set k v) values (if off then ["phase" .= String "off"] else additions)) i.params)
  let remaining = maybe False (\i -> text desired ["data", "revision"] /= text i.params ["data", "revision"]) declared
  (,remaining) <$> case prior of
    Just v | field v "data" == field desired "data" -> pure (uid v)
    _ -> do
      valid <- current
      unless valid (again "Bootstrap attempt changed")
      uid <$> write api prior (annotated desired)

-- Whether somebody changed the parameters behind the declaration's back.
altered :: API -> Maybe Isolation -> IO Bool
altered _ Nothing = pure False
altered api (Just i) = (/= declared i.params) . maybe K.empty declared <$> get api isolationParameters
  where
    -- The rollout's own progress is not declared.
    declared v = case field v "data" of
      Object o -> K.filterWithKey (\k _ -> k /= "phase" && not ("revoked." `T.isPrefixOf` Key.toText k)) o
      _ -> K.empty

-- The declared policy with the live exceptions added.
widen :: Value -> Value -> Value
widen live target
  | null additions = target
  | otherwise = set "revision" (String ("widened-" <> text target ["revision"])) (foldr (uncurry set) target additions)
  where
    entries v k = filter (not . T.null) (T.splitOn "," (text v [k]))
    additions =
      [ (k, String (if "*" `elem` both then "*" else T.intercalate "," both))
      | Object o <- [live],
        k <- K.keys o,
        "exempt." `T.isPrefixOf` Key.toText k,
        let declared = entries target k,
        let both = declared ++ filter (`notElem` declared) (entries live k),
        both /= declared && declared /= ["*"]
      ]

-- Exceptions that this cluster enforced earlier and no longer grants.
-- They stay listed, so that an interrupted eviction resumes.
revoked :: Value -> Value -> [(Key, Value)]
revoked live desired =
  [ ("revoked." <> Key.fromText ns) .= T.intercalate "," remaining
  | ns <- unique [ns | Object o <- [live], k <- K.keys o, prefix <- ["exempt.", "revoked."], Just ns <- [T.stripPrefix prefix (Key.toText k)]],
    let entries prefix v = filter (not . T.null) (T.splitOn "," (text v [Key.fromText (prefix <> ns)])),
    let granted = entries "exempt." desired,
    let remaining = if "*" `elem` granted then [] else filter (`notElem` granted) (unique (entries "revoked." live ++ entries "exempt." live)),
    not (null remaining)
  ]
  where
    unique = foldr (\x xs -> if x `elem` xs then xs else x : xs) []

-- A cluster that bootstrap sees for the first time can still hold work
-- from an earlier installation.
anyPods :: API -> IO Bool
anyPods (API config _ _ report) = do
  (code, out, err) <- kubectl (count report) config ["get", "--raw=/api/v1/pods?limit=1"] ""
  case (code, decodeStrict' out) of
    (ExitSuccess, Just v) | kind v == "PodList", Array xs <- field v "items" -> pure (not (null xs))
    _ -> again ("Cannot list existing Pods: " ++ B.unpack err)

-- The API compiles policies and observes their parameters asynchronously.
-- A rejected preview reports what this server applies, including what the
-- mutation did before validation.
confirmIsolation :: API -> IO Bool -> Value -> IO ()
confirmIsolation api@(API config _ _ report) current declared = retryWhile report current $ do
  live <- get api declared >>= maybe (fail "Missing Pod isolation parameters") pure
  let value k = text live ["data", k]
      pod =
        object
          [ "apiVersion" .= String "v1",
            "kind" .= String "Pod",
            "metadata" .= object ["name" .= String "idr-isolation-probe", "namespace" .= String "idr-isolation", "annotations" .= object ["idr.io/isolation-policy" .= String "none"]],
            "spec"
              .= object
                [ "serviceAccountName" .= String "probe",
                  "securityContext" .= object ["runAsNonRoot" .= True, "runAsUser" .= Number 1000, "seccompProfile" .= object ["type" .= String "RuntimeDefault"]],
                  "containers" .= [object ["name" .= String "probe", "image" .= String "probe.invalid/none", "securityContext" .= object ["allowPrivilegeEscalation" .= False, "capabilities" .= object ["drop" .= [String "ALL"]]]]]
                ]
          ]
      enforced = value "phase" == "enforced"
      expected =
        T.unwords
          [ "validation=" <> value "policy",
            "revision=" <> value "revision",
            "phase=" <> value "phase",
            "mutation=" <> value "policy",
            "hostUsers=" <> if enforced then "false" else "omitted",
            "selected=" <> if enforced then "true" else "false"
          ]
  (_, _, err) <- kubectl (count report) config ["create", "--dry-run=server", "-f", "-"] (BL.toStrict (encode pod))
  unless (T.encodeUtf8 expected `B.isInfixOf` err) (again ("Waiting for Pod isolation admission: " ++ B.unpack err))

-- Bindings refer to a namespace by UID, so that they never apply to a
-- later namespace of the same name.
resolveNamespaces :: API -> Map.Map Text Text -> Value -> IO Value
resolveNamespaces api pins = walk
  where
    walk v@(Object o)
      | K.keys o == ["__idrNamespaceUID"] = do
          let ns = object ["apiVersion" .= String "v1", "kind" .= String "Namespace", "metadata" .= object ["name" .= text v ["__idrNamespaceUID"]]]
          live <- get api ns >>= maybe (again ("Waiting for " ++ T.unpack (identity ns))) pure
          unless (text live ["status", "phase"] == "Active" && maybe True (== uid live) (Map.lookup (identity ns) pins)) (fail ("Replaced or terminating " ++ T.unpack (identity ns)))
          pure (String (uid live))
      | otherwise = Object <$> traverse walk o
    walk (Array xs) = Array <$> traverse walk xs
    walk v = pure v

-- Stands for the UID of an object that is about to be created.
announcement :: Text
announcement = "pending"

-- An object that bootstrap installed and a declaration no longer has: its
-- identity, its plural, the annotation with bootstrap's claim on it, and
-- why it may go.
data Withdrawal = Withdrawal Value Text Key Class

inventoryEntry :: Inventory -> Text -> Maybe Withdrawal
inventoryEntry declared key = case T.splitOn "/" key of
  [kindName', ns, objectName] -> Just (Withdrawal (reference declared.apiVersion kindName' ns objectName) declared.plural "idr.io/infrastructure" D.Inventory)
  _ -> Nothing

-- What a record stands for, with its place in the order of withdrawal: an
-- infrastructure object by its key, a grant by its identity. Nothing for
-- other records.
withdrawable :: Text -> Maybe (Int, Withdrawal)
withdrawable key = case reverse (T.splitOn "/" key) of
  objectName : ns : _ ->
    let known = [(rank, class', reference v k ns objectName, p) | (rank, Kind class' v k p) <- zip [0 ..] Kernel.kinds]
        installed = [(rank, Withdrawal r p "idr.io/infrastructure" class') | (rank, class', r, p) <- known, infrastructureKey r == key]
        granted = [(rank, Withdrawal r p "idr.io/bootstrap" class') | (rank, class', r, p) <- known, class' == D.Authority, identity r == key]
     in listToMaybe (installed ++ granted)
  _ -> Nothing

reference :: Text -> Text -> Text -> Text -> Value
reference version' kindName' ns objectName = object ["apiVersion" .= version', "kind" .= kindName', "metadata" .= object (("name" .= objectName) : ["namespace" .= ns | ns /= ""])]

-- Leaves an object that the declaration still has under another record,
-- as when it moves between a wave and an inventory.
remove :: API -> IO Bool -> Text -> Set.Set Text -> Withdrawal -> Text -> IO ()
remove api@(API _ _ _ report) current token declared (Withdrawal doc plural' claim class') pinned = retryWhile report current $ do
  live <- fetch api doc
  forM_ live $ \v -> do
    let running = kind doc `elem` ["Job", "CronJob"] && field (field v "status") "active" `notElem` [Null, Number 0, Array mempty]
        ephemeral = flip any [["spec"], ["spec", "template", "spec"], ["spec", "jobTemplate", "spec", "template", "spec"]] $ \path ->
          case foldl field v (path ++ ["volumes"]) of
            Array volumes -> any (\volume -> field volume "ephemeral" /= Null) volumes
            _ -> False
        recorded = uid v == pinned
        facts =
          D.Facts
            { D.recorded = recorded,
              -- A move from an inventory to grants can replace the mark
              -- before removing the old record. The UID stays the same.
              D.claimed = text (meta v) ["annotations", claim] == token || recorded && claimed token v,
              D.declared = Set.member (uid v) declared,
              D.terminating = terminating v,
              D.finalizers = field (meta v) "finalizers" `notElem` [Null, Array mempty],
              D.loadBalancer = kind doc == "Service" && text v ["spec", "type"] == "LoadBalancer",
              D.ephemeral = ephemeral,
              D.running = running
            }
        keep reason = logLine ("Keeping " ++ T.unpack (identity doc) ++ ", which " ++ reason)
    case Kernel.withdraw class' facts of
      Leave -> pure ()
      Disputed -> fail ("Ownership changed for " ++ T.unpack (identity doc))
      KeepFinalizers -> keep "has finalizers"
      KeepLoadBalancer -> keep "is a LoadBalancer Service"
      KeepEphemeral -> keep "has Pods with ephemeral volumes"
      Orphan -> delete "Orphan" v
      Delete -> delete "Background" v
  where
    delete propagation v = discard api current propagation plural' doc v >> logLine ("Withdrew " ++ T.unpack (identity doc))

-- Deletes exactly the version that was read.
discard :: API -> IO Bool -> Text -> Text -> Value -> Value -> IO ()
discard (API config election _ report) current propagation plural' doc v = do
  valid <- current
  leader <- held election
  unless (valid && leader) (again "Lost bootstrap ownership")
  let version' = text doc ["apiVersion"]
      ns = namespace doc
      path = (if T.any (== '/') version' then "/apis/" else "/api/") <> version' <> (if ns == "" then "" else "/namespaces/" <> ns) <> "/" <> plural' <> "/" <> name doc
      options = object ["apiVersion" .= String "v1", "kind" .= String "DeleteOptions", "propagationPolicy" .= propagation, "preconditions" .= object ["uid" .= uid v, "resourceVersion" .= version v]]
  (code, _, err) <- kubectl (count report) config ["delete", "--raw=" ++ T.unpack path, "-f", "-"] (BL.toStrict (encode options))
  unless (code == ExitSuccess) (again ("Cannot delete " ++ T.unpack (identity doc) ++ ": " ++ B.unpack err))
  count report Removed

-- The Pod Security level of a state namespace follows its declaration.
-- Nothing else of a namespace changes after bootstrap has created it.
relabel :: API -> IO Bool -> Value -> IO ()
relabel api@(API _ _ _ report) current doc = retryWhile report current $ do
  live <- get api doc >>= maybe (again ("Waiting for " ++ T.unpack (identity doc))) pure
  let level = text (meta doc) ["labels", "pod-security.kubernetes.io/enforce"]
  unless (text (meta live) ["labels", "pod-security.kubernetes.io/enforce"] == level) $ do
    valid <- current
    unless valid (again "Bootstrap attempt changed")
    let step op path value = object ["op" .= String op, "path" .= String path, "value" .= String value]
        body = [step "test" "/metadata/uid" (uid live), step "test" "/metadata/resourceVersion" (version live), step "add" "/metadata/labels/pod-security.kubernetes.io~1enforce" level]
    void (call api "patch" ["--type=json", "-p", T.unpack (encodeText body)] (condition live doc))
    logLine ("Pod Security level " ++ T.unpack level ++ " for " ++ T.unpack (identity doc))
