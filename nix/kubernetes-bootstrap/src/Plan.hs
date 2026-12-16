{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Plan where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.List (partition, sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.Process (ChildStderr (InheritStderr), readProcessBytes)
import System.Directory (doesDirectoryExist, listDirectory)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeExtension, (</>))

data Inputs = Inputs Text (Map.Map Text State) (Maybe FilePath) [Value] [Wave] (Maybe Isolation) (Map.Map Text Inventory) (Set.Set Text)

-- The bundle of a state declaration, and what it may ask for at most.
data State = State {bundle :: FilePath, allowed :: Maybe Allowed}
  deriving (Generic, FromJSON)

data Allowed = Allowed {namespaces :: [Text], podSecurity :: Text}
  deriving (Generic, FromJSON)

data Wave = Wave {files :: [FilePath], resources :: [Value]}
  deriving (Generic, FromJSON)

instance FromJSON Inputs where
  parseJSON = withObject "bootstrap inputs" $ \o -> Inputs <$> o .: "cluster" <*> o .: "states" <*> o .: "enrollment" <*> o .: "grants" <*> o .: "infrastructure" <*> o .: "isolation" <*> o .: "inventories" <*> o .:? "approvedReplacements" .!= Set.empty

-- The parameters omit the phase, which depends on the live cluster.
data Isolation = Isolation {params :: Value, policies :: [Value], access :: [Value]}
  deriving (Generic, FromJSON, ToJSON)

-- A complete list of one kind. Bootstrap withdraws what it installed
-- earlier and no longer finds here.
data Inventory = Inventory {apiVersion, kindName, plural :: Text, objects :: [Value]}
  deriving (Generic, FromJSON, ToJSON)

data Plan = Plan {cluster :: Text, initial :: [Value], header :: Maybe Value, enrollmentGrants :: [Value], grants :: [Value], infrastructure :: [[Value]], isolation :: Maybe Isolation, inventories :: Map.Map Text Inventory, approvedReplacements :: Set.Set Text}
  deriving (Generic, FromJSON, ToJSON)

-- Agent issuance needs its ClusterRole. Keep the waves in order, but
-- release enrollment as soon as the wave supplying that role finishes.
requiresRole :: [Value] -> Value -> Bool
requiresRole bindings v =
  kind v == "ClusterRole" && any (\b -> text b ["roleRef", "kind"] == "ClusterRole" && text b ["roleRef", "name"] == name v) bindings

-- What nothing can rebuild: the registry of enrolled workers and the
-- namespaces around it. A state namespace names its owner.
permanent :: Plan -> Value -> Bool
permanent plan v = Just v == header plan || (kind v == "Namespace" && text (meta v) ["annotations", "idr.io/namespace-owner"] == "")

-- Whether a live object still has everything that its declaration sets.
-- The API omits empty values and writes some others in its own form. Then
-- this is False and applying the declaration again changes nothing.
covers :: Value -> Value -> Bool
covers Null _ = True
covers (Object wanted) live = all (\(k, v) -> covers v (field live k)) (K.toList wanted)
covers (Array wanted) (Array live) = length wanted == length live && and (zipWith covers (toList wanted) (toList live))
covers wanted live = wanted == live || blank wanted && blank live
  where
    blank v = v `elem` [Null, String "", Bool False, Number 0, Array mempty]

-- The drain controller exports one seed alongside its RBAC. Accept exactly
-- that object here so grants can never carry arbitrary ConfigMap data.
drainLock :: Value
drainLock =
  object
    [ "apiVersion" .= String "v1",
      "kind" .= String "ConfigMap",
      "metadata" .= object ["namespace" .= String "kube-system", "name" .= String "idr-worker-drain"],
      "data" .= object ["version" .= String "1"]
    ]

isolationParameters :: Value
isolationParameters = object ["apiVersion" .= String "v1", "kind" .= String "ConfigMap", "metadata" .= object ["name" .= String "idr-pod-isolation", "namespace" .= String "kube-system"]]

field :: Value -> Key -> Value
field (Object o) k = maybe Null id (K.lookup k o)
field _ _ = Null

text :: Value -> [Key] -> Text
text v keys = case foldl field v keys of
  String s -> s
  _ -> ""

set :: Key -> Value -> Value -> Value
set k v (Object o) = Object (K.insert k v o)
set k v _ = object [k .= v]

meta :: Value -> Value
meta v = field v "metadata"

annotate :: Key -> Text -> Value -> Value
annotate k s v = set "metadata" (set "annotations" (set k (String s) (field (meta v) "annotations")) (meta v)) v

name, namespace, kind, uid, version :: Value -> Text
name v = text (meta v) ["name"]
namespace v = text (meta v) ["namespace"]
kind v = text v ["kind"]
uid v = text (meta v) ["uid"]
version v = text (meta v) ["resourceVersion"]

identity :: Value -> Text
identity v = T.intercalate "/" [kind v, namespace v, name v]

-- Versions served for the same group address the same object.
infrastructureKey :: Value -> Text
infrastructureKey v = "infrastructure/" <> fst (T.breakOnEnd "/" (text v ["apiVersion"])) <> identity v

render :: Wave -> IO [Value]
render (Wave paths native) = do
  docs <- concat <$> mapM readPath paths
  concat <$> mapM expand (docs ++ native)
  where
    readPath path = do
      directory <- doesDirectoryExist path
      if directory
        then do
          names <- sort . filter ((`elem` [".yaml", ".yml", ".json"]) . takeExtension) <$> listDirectory path
          when (null names) (fail ("No infrastructure manifests in " ++ path))
          concat <$> mapM (readDocs . (path </>)) names
        else readDocs path
    readDocs path = do
      (status, output) <- readProcessBytes InheritStderr "idr-kubernetes-manifests" [path]
      unless (status == ExitSuccess) (fail ("Invalid infrastructure manifest " ++ path))
      docs <- either fail pure (eitherDecodeStrict' output)
      pure (filter (/= Null) docs)
    expand v
      | kind v == "List", text v ["apiVersion"] == "v1", Array xs <- field v "items" = concat <$> mapM expand (toList xs)
      | otherwise = pure [v]

-- kubectl also flattens objects with a top-level items array regardless
-- of kind. Every write must address just the object validated here.
single :: Value -> Bool
single v = case field v "items" of
  Array _ -> False
  _ -> True

checkInfrastructure :: [Value] -> [Value] -> Value -> IO ()
checkInfrastructure spaces protected v = do
  let segment s = not (T.null s) && s /= "." && s /= ".." && T.all (\c -> c `elem` (['A' .. 'Z'] ++ ['a' .. 'z'] ++ ['0' .. '9'] ++ ".-_:")) s
      validVersion = case T.splitOn "/" (text v ["apiVersion"]) of
        ["v1"] -> True
        [group, revision] -> segment group && segment revision
        _ -> False
      annotations = field (meta v) "annotations"
      forbidden = ["idr.io/bootstrap", "idr.io/bootstrap-attempt", "idr.io/infrastructure", "idr.io/namespace-owner", "idr.io/state", "kubectl.kubernetes.io/last-applied-configuration"]
      free = all ((== Null) . field annotations) forbidden && all ((== Null) . field (meta v)) ["managedFields", "generateName"] && field v "status" == Null
      reserved = namespace v `elem` ("idr-enrollment" : map name spaces) || (kind v == "Namespace" && name v `elem` ["kube-system", "idr-enrollment"]) || identity v `elem` ("ConfigMap/kube-system/idr-kubernetes-bootstrap" : "ConfigMap/kube-system/idr-pod-isolation" : map identity (drainLock : protected))
  unless (validVersion && segment (name v) && segment (kind v) && (namespace v == "" || segment (namespace v)) && kind v `notElem` ["Secret", "List"] && free && not reserved) $
    fail ("Invalid or protected infrastructure resource " ++ T.unpack (identity v))

load :: (FromJSON a) => FilePath -> IO a
load file = either fail pure =<< eitherDecodeFileStrict' file

loadList :: FilePath -> IO [Value]
loadList path = do
  v <- load path
  unless (kind v == "List" && text v ["apiVersion"] == "v1") (fail ("Expected a v1 List in " ++ path))
  case fromJSON (field v "items") of
    Success xs -> pure xs
    Error e -> fail e

-- A state's namespaces, admission, grants and rights for maintenance.
loadState :: (Text, State) -> IO ([Value], [Value], [Value], [Value])
loadState (owner, State dir limits) = do
  names <- sort <$> listDirectory (dir </> "new")
  ns <- forM names $ \file -> do
    v <- load (dir </> "new" </> file)
    unless (name v == T.pack file && text (meta v) ["annotations", "idr.io/namespace-owner"] == owner) (refuse (" needs the bundle of the declaration " ++ T.unpack owner))
    forM_ limits $ \limit -> do
      unless (any (`matches` name v) limit.namespaces) (refuse (" may not have the namespace " ++ file))
      unless (elem (text (meta v) ["labels", "pod-security.kubernetes.io/enforce"]) (atLeast limit.podSecurity)) (refuse (" may not have a Pod Security level below " ++ T.unpack limit.podSecurity ++ " in the namespace " ++ file))
    pure v
  let lists folder = concat <$> mapM (\file -> loadList (dir </> folder </> file ++ ".json")) names
  limited <- concat <$> mapM (loadList . ((dir </> "maintenance") </>)) names
  (,,,) ns <$> lists "admission" <*> lists "access" <*> pure limited
  where
    refuse reason = fail ("states." ++ T.unpack owner ++ reason)
    matches entry ns = maybe (entry == ns) (`T.isPrefixOf` ns) (T.stripSuffix "*" entry)
    atLeast level = dropWhile (/= level) ["privileged", "baseline", "restricted"]

prepare :: FilePath -> FilePath -> IO ()
prepare source target = do
  Inputs owner states enrollment extra waves isolated complete approved <- load source
  rendered <- mapM render waves
  (managed, stated, delegated, limited) <- mconcat <$> mapM loadState (Map.toList states)
  forM_ (Map.toList (Map.fromListWith (++) [(name v, [text (meta v) ["annotations", "idr.io/namespace-owner"]]) | v <- managed])) $ \(ns, owners) ->
    when (length owners > 1) (fail ("Several states declare the namespace " ++ T.unpack ns ++ ": " ++ T.unpack (T.intercalate ", " (sort owners))))
  (reserved, registry, roles, guarded) <- case enrollment of
    Nothing -> pure ([], Nothing, [], [])
    Just dir -> do
      let root = dir </> "enrollment"
      ns <- load (root </> "new/namespace.json")
      v <- load (root </> "new/registry.json")
      let expected = object ["version" .= (2 :: Int), "cluster" .= owner]
      unless (kind v == "ConfigMap" && text v ["apiVersion"] == "v1" && namespace v == name ns && field v "immutable" == Bool True && field v "data" == object ["registry.json" .= encodeText expected]) (fail "Expected an immutable v2 header for this cluster and registry namespace")
      (accounts, permissions) <- partition ((== "Namespace") . kind) <$> loadList (root </> "grants.json")
      guard <- loadList (root </> "admission.json")
      pure (ns : accounts, Just v, permissions, guard)
  let admission = stated ++ guarded
      ns = reserved ++ managed
      (locks, permissions) = partition (== drainLock) extra
      -- Never hand out these rights without the policies that limit them.
      rollout = maybe [] (\i -> i.access ++ limited) isolated
      rbac = roles ++ permissions ++ delegated ++ rollout
      seeds = ns ++ maybe [] pure registry ++ locks
      own = seeds ++ maybe [] (pure . (.params)) isolated ++ admission ++ rbac
      provisioned = maybe [] (.policies) isolated ++ concat rendered
      inventoried = [(i, v) | i <- Map.elems complete, v <- i.objects]
      valid v = not (T.null (name v)) && T.all (`notElem` ("/%" :: String)) (name v) && meta v /= Null && null (filter ((/= Null) . field (meta v)) ["uid", "resourceVersion", "ownerReferences", "deletionTimestamp"])
      allObjects = own ++ provisioned ++ map snd inventoried
  unless (all (\v -> valid v && single v) allObjects && Set.size (Set.fromList (map infrastructureKey allObjects)) == length allObjects) (fail "Invalid or duplicate bootstrap resource")
  mapM_ (checkInfrastructure ns own) (provisioned ++ map snd inventoried)
  forM_ inventoried $ \(i, v) ->
    unless (text v ["apiVersion"] == i.apiVersion && kind v == i.kindName) (fail ("Wrong kind in inventory: " ++ T.unpack (identity v)))
  forM_ ns $ \v -> unless (kind v == "Namespace" && text v ["apiVersion"] == "v1" && namespace v == "" && name v /= "kube-system") (fail "Invalid bootstrap namespace")
  forM_ admission $ \v -> unless (kind v `elem` ["ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"] && text v ["apiVersion"] == "admissionregistration.k8s.io/v1") (fail "Expected a generated admission policy or binding")
  forM_ rbac $ \v -> do
    let local = kind v `elem` ["Role", "RoleBinding"]
    unless ((local || kind v `elem` ["ClusterRole", "ClusterRoleBinding"]) && text v ["apiVersion"] == "rbac.authorization.k8s.io/v1" && local == (namespace v /= "")) (fail ("Invalid bootstrap grant " ++ T.unpack (identity v)))
  let (agents, other) = partition (requiresRole roles) permissions
  BL.writeFile target (encode (Plan owner seeds registry (agents ++ roles) (admission ++ other ++ delegated ++ rollout) rendered isolated complete approved))

encodeText :: (ToJSON a) => a -> Text
encodeText = T.decodeUtf8 . BL.toStrict . encode
