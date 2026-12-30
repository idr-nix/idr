-- | Applies a Grafana's declared resources through its API, while the mesh
-- service follows this instance's declaration: the one that an instance
-- received last. A pass writes only what differs from the declaration, and
-- removes what it applied before and no longer declares; resources made by
-- hand stay.
module IDR.Grafana.Provision.Apply
  ( Settings (..),
    Standing (..),
    run,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception, SomeException, finally, fromException, throwIO, try)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson (FromJSON (..), ToJSON (..), Value (..), object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as LBS
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Vector qualified as Vector
import IDR.Common.File (Durability (..), privateFile, write)
import IDR.Common.Log (describe, logLine)
import IDR.Grafana.Provision.Api
import IDR.Grafana.Provision.Json
import System.Directory (removeFile)
import System.Exit (exitFailure)
import System.Systemd.Daemon (notifyReady)

-- | Whether the mesh service follows this instance's declaration, and then
-- its generation: when an instance first saw it, which grows with every newer
-- declaration; or that the mesh cannot tell yet.
data Standing = Current Int64 | Behind Text | Undecided Text

data Settings = Settings
  { bundlePath :: FilePath,
    url :: String,
    -- The host to ask for, where Grafana answers no other.
    host :: Maybe String,
    keyPath :: FilePath,
    -- The unit's credentials, which hold the bundle's secrets.
    credentials :: FilePath,
    metrics :: Maybe FilePath,
    leasePath :: Maybe FilePath,
    -- The data sources' provisioning file, and the one that Grafana reads.
    datasources :: Maybe (FilePath, FilePath),
    interval :: Int,
    once :: Bool,
    standing :: IO Standing
  }

data Folder = Folder
  { folderUid :: Text,
    title :: Text,
    parent :: Maybe Text,
    permissions :: [Value]
  }

instance FromJSON Folder where
  parseJSON = withObject "folder" $ \o ->
    Folder <$> o .: "uid" <*> o .: "title" <*> o .:? "parent" <*> o .:? "permissions" .!= []

data Dashboard = Dashboard
  { dashboardUid :: Text,
    apiVersion :: Text,
    spec :: Value,
    folder :: Maybe Text,
    dashboardEdits :: Bool,
    sourcePath :: Text
  }

instance FromJSON Dashboard where
  parseJSON = withObject "dashboard" $ \o ->
    Dashboard <$> o .: "uid" <*> o .: "apiVersion" <*> o .: "spec" <*> o .:? "folder" <*> o .:? "allowEdits" .!= False <*> o .:? "sourcePath" .!= ""

data Bundle = Bundle
  { manager :: Text,
    primaryOrganization :: Maybe Text,
    organizations :: Set Text,
    folders :: [Folder],
    dashboards :: [Dashboard],
    templates :: [Value],
    contactPoints :: [Value],
    muteTimings :: [Value],
    policies :: Maybe Value,
    ruleGroups :: [Value],
    plugins :: [Value],
    correlations :: [Value]
  }

instance FromJSON Bundle where
  parseJSON = withObject "bundle" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "a bundle of another version")
    Bundle
      <$> o .: "manager"
      <*> o .:? "primaryOrganization"
      <*> o .:? "organizations" .!= Set.empty
      <*> o .:? "folders" .!= []
      <*> o .:? "dashboards" .!= []
      <*> o .:? "templates" .!= []
      <*> o .:? "contactPoints" .!= []
      <*> o .:? "muteTimings" .!= []
      <*> o .:? "policies"
      <*> o .:? "ruleGroups" .!= []
      <*> o .:? "plugins" .!= []
      <*> o .:? "correlations" .!= []

-- | What the provisioner applied apart from folders and dashboards, which
-- carry it in their own annotations. The root folder keeps it, and a pass
-- replaces it once it removed what it no longer declares.
data Managed = Managed
  { templateNames :: Set Text,
    contactPointUids :: Set Text,
    muteTimingNames :: Set Text,
    policyTree :: Bool,
    ruleGroupKeys :: Set (Text, Text),
    pluginIds :: Set Text,
    -- By the uid of the correlation's source and its declaration's digest.
    correlationUids :: Map (Text, Text) Text,
    prunableDatasources :: Set Value,
    -- The digests of the declarations that Grafana holds as they were applied.
    digests :: Set Text
  }
  deriving (Eq)

instance FromJSON Managed where
  parseJSON = withObject "managed" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "a record of another version")
    Managed
      <$> o .:? "templates" .!= Set.empty
      <*> o .:? "contactPoints" .!= Set.empty
      <*> o .:? "muteTimings" .!= Set.empty
      <*> o .:? "policies" .!= False
      <*> o .:? "ruleGroups" .!= Set.empty
      <*> o .:? "plugins" .!= Set.empty
      <*> o .:? "correlations" .!= Map.empty
      <*> o .:? "datasources" .!= Set.empty
      <*> o .:? "digests" .!= Set.empty

instance ToJSON Managed where
  toJSON m =
    object
      [ "version" .= (1 :: Int),
        "templates" .= templateNames m,
        "contactPoints" .= contactPointUids m,
        "muteTimings" .= muteTimingNames m,
        "policies" .= policyTree m,
        "ruleGroups" .= ruleGroupKeys m,
        "plugins" .= pluginIds m,
        "correlations" .= correlationUids m,
        "datasources" .= prunableDatasources m,
        "digests" .= digests m
      ]

-- | What either record manages, with the second's uid of a correlation. A
-- declaration that differs between them has no digest: until a pass has
-- written it, Grafana may hold either.
unite :: Managed -> Managed -> Managed
unite a b =
  Managed
    (Set.union (templateNames a) (templateNames b))
    (Set.union (contactPointUids a) (contactPointUids b))
    (Set.union (muteTimingNames a) (muteTimingNames b))
    (policyTree a || policyTree b)
    (Set.union (ruleGroupKeys a) (ruleGroupKeys b))
    (Set.union (pluginIds a) (pluginIds b))
    (Map.union (correlationUids b) (correlationUids a))
    (Set.union (prunableDatasources a) (prunableDatasources b))
    (Set.intersection (digests a) (digests b))

-- | The service follows another declaration now: the pass stops.
newtype Superseded = Superseded Text deriving (Show)

instance Exception Superseded

-- | The mesh cannot tell any more whether the service follows this
-- declaration: the pass stops, and the next one comes soon.
newtype Undetermined = Undetermined Text deriving (Show)

instance Exception Undetermined

data Context = Context
  { api :: Api,
    bundle :: Bundle,
    generation :: Int64,
    -- The provisioner's user, as Grafana names the author of a change.
    me :: Text,
    -- Grafana redacts secrets. Refresh them until a whole pass succeeds.
    refreshSecrets :: Bool,
    settings :: Settings
  }

-- Annotations and labels -----------------------------------------------------

managedBy, managerId, allowsEdits, sourcePathKey, checksumKey, folderKey, messageKey, updatedBy, createdBy, generationKey, managedKey, rootLabel :: Text
managedBy = "grafana.app/managedBy"
managerId = "grafana.app/managerId"
allowsEdits = "grafana.app/managerAllowsEdits"
sourcePathKey = "grafana.app/sourcePath"
checksumKey = "grafana.app/sourceChecksum"
folderKey = "grafana.app/folder"
messageKey = "grafana.app/message"
updatedBy = "grafana.app/updatedBy"
createdBy = "grafana.app/createdBy"
generationKey = "idr/generation"
managedKey = "idr/managed"
rootLabel = "idr/root"

-- | The annotations that the provisioner sets on what it manages.
ours :: [Text]
ours = [managedBy, managerId, allowsEdits, sourcePathKey, checksumKey, folderKey, messageKey, generationKey]

metadataOf :: Value -> Value
metadataOf value = fromMaybe (object []) (field "metadata" value)

annotationsOf :: Value -> KeyMap.KeyMap Value
annotationsOf value = case field "annotations" (metadataOf value) of
  Just (Object found') -> found'
  _ -> KeyMap.empty

labelsOf :: Value -> KeyMap.KeyMap Value
labelsOf value = case field "labels" (metadataOf value) of
  Just (Object found') -> found'
  _ -> KeyMap.empty

annotation :: Text -> Value -> Maybe Text
annotation key value = case KeyMap.lookup (Key.fromText key) (annotationsOf value) of
  Just (String text) -> Just text
  _ -> Nothing

readInt :: Text -> Maybe Int64
readInt text = case reads (Text.unpack text) of
  [(number, "")] -> Just number
  _ -> Nothing

without :: [Text] -> KeyMap.KeyMap Value -> KeyMap.KeyMap Value
without keys held = foldr (KeyMap.delete . Key.fromText) held keys

collection :: Text -> Text -> Text
collection groupVersion resource = "/apis/" <> groupVersion <> "/namespaces/default/" <> resource

-- A request that may find nothing to remove.
remove :: Api -> Text -> IO ()
remove api' path = do
  (status, answer) <- call api' "DELETE" path Nothing
  unless ((status >= 200 && status < 300) || status == 404) (throwIO (ApiError "DELETE" path status answer))

retrying :: [Int] -> Int -> IO a -> IO a
retrying statuses attempts action = do
  result <- try action
  case result of
    Right value -> pure value
    Left problem@(ApiError _ _ status _)
      | attempts > 1 && status `elem` statuses -> do
          threadDelay 200000
          retrying statuses (attempts - 1) action
      | otherwise -> throwIO problem

-- Folders and dashboards -----------------------------------------------------

data Resource = Resource
  { groupVersion :: Text,
    resource :: Text,
    kind :: Text,
    name :: Text,
    body :: Value,
    placedIn :: Maybe Text,
    edits :: Bool,
    source :: Text
  }

checksumOf :: Resource -> Text
checksumOf r = digestOf (canonical (object ["spec" .= body r, "folder" .= placedIn r, "allowEdits" .= edits r, "sourcePath" .= source r]))

-- | Whether the resource is the declaration's, last written by this
-- provisioner or edited where the declaration allows edits.
unchanged :: Context -> Resource -> Value -> Bool
unchanged context r existing =
  annotation managedBy existing == Just "kubectl"
    && annotation managerId existing == Just (manager (bundle context))
    && annotation checksumKey existing == Just (checksumOf r)
    && (edits r || author == Just (me context))
  where
    author = Text.takeWhileEnd (/= ':') <$> maybe (annotation createdBy existing) Just (annotation updatedBy existing)

-- | Creates or replaces a resource. A resource of another manager is
-- released first, as Grafana refuses to change the manager of a resource.
-- Returns False when a newer declaration wrote it, so that its permissions
-- stay as well.
sync :: Context -> Resource -> IO Bool
sync context r = retrying [409, 412] 3 $ do
  existing <- found (api context) path
  case existing of
    Nothing -> True <$ expect (api context) "POST" (base <> strict) (Just (objectWith (object ["name" .= name r, "annotations" .= wanted KeyMap.empty, "labels" .= labelled KeyMap.empty])))
    Just current
      | maybe False (> generation context) (annotation generationKey current >>= readInt) ->
          False <$ logLine ("Leaving " <> Text.unpack path <> ", which a newer declaration wrote.")
      | unchanged context r current -> pure True
      | otherwise -> do
          now <-
            if isJust (annotation managedBy current) && annotation managerId current /= Just (manager (bundle context))
              then do
                _ <- expect (api context) "PUT" (path <> strict) (Just (setField "metadata" (setField "annotations" (Object (without [managedBy, managerId, allowsEdits] (annotationsOf current))) (metadataOf current)) current))
                maybe (throwIO (ApiError "GET" path 404 "")) pure =<< found (api context) path
              else pure current
          let metadata = setField "labels" (Object (labelled (labelsOf now))) (setField "annotations" (Object (wanted (annotationsOf now))) (metadataOf now))
          True <$ expect (api context) "PUT" (path <> strict) (Just (objectWith metadata))
  where
    base = collection (groupVersion r) (resource r)
    path = base <> "/" <> name r
    strict = "?fieldValidation=Strict"
    objectWith metadata = object ["apiVersion" .= groupVersion r, "kind" .= kind r, "metadata" .= metadata, "spec" .= body r]
    labelled = KeyMap.insert (Key.fromText rootLabel) (String (manager (bundle context)))
    wanted held =
      KeyMap.union
        ( KeyMap.fromList
            [ (Key.fromText key, String value)
            | (key, value) <-
                [ (managedBy, "kubectl"),
                  (managerId, manager (bundle context)),
                  (sourcePathKey, source r),
                  (checksumKey, checksumOf r),
                  (messageKey, "idr generation " <> showText (generation context)),
                  (generationKey, showText (generation context))
                ]
                  ++ [(allowsEdits, "true") | edits r]
                  ++ maybe [] (\uid -> [(folderKey, uid)]) (placedIn r)
            ]
        )
        (without ours held)

showText :: (Show a) => a -> Text
showText = Text.pack . show

folderResource :: Folder -> Resource
folderResource f = Resource "folder.grafana.app/v1" "folders" "Folder" (folderUid f) (object ["title" .= title f]) (parent f) False "idr.grafana.folders"

dashboardResource :: Dashboard -> Resource
dashboardResource d = Resource (apiVersion d) "dashboards" "Dashboard" (dashboardUid d) (spec d) (folder d) (dashboardEdits d) (sourcePath d)

-- | A folder's permissions by role, which replace all of the folder's own.
syncPermissions :: Context -> Folder -> IO ()
syncPermissions context f = do
  let path = "/api/folders/" <> folderUid f <> "/permissions"
      wantedList = permissions f
      own item = field "inherited" item /= Just (Bool True)
      key item = (field "role" item, field "userId" item, field "teamId" item, field "permission" item)
      wantedKeys = Set.fromList [(field "role" item, Nothing, Nothing, field "permission" item) | item <- wantedList]
      normalise (role, user, team, level) = (role, nonZero user, nonZero team, level)
      nonZero (Just (Number 0)) = Nothing
      nonZero other = other
  held <- expect (api context) "GET" path Nothing
  heldKeys <- case held of
    Array items -> pure (Set.fromList [normalise (key item) | item <- Vector.toList items, own item])
    _ -> fail ("Expected a list of permissions at " <> Text.unpack path)
  unless (heldKeys == wantedKeys) $
    () <$ expect (api context) "POST" path (Just (object ["items" .= wantedList]))

-- | The resources that this provisioner manages, by its label.
listed :: Context -> Text -> Text -> IO [Value]
listed context groupVersion' resource' = go Nothing
  where
    go continue = do
      let query = "?labelSelector=" <> rootLabel <> "%3D" <> manager (bundle context) <> "&limit=500" <> maybe "" ("&continue=" <>) continue
      page <- expect (api context) "GET" (collection groupVersion' resource' <> query) Nothing
      let items = case field "items" page of
            Just (Array values) -> Vector.toList values
            _ -> []
      case field "metadata" page >>= textField "continue" of
        Just next | not (Text.null next) -> (items ++) <$> go (Just next)
        _ -> pure items

-- | Whether this provisioner may remove the resource: it manages it, and no
-- newer declaration wrote it.
removable :: Context -> Value -> Bool
removable context item =
  annotation managerId item == Just (manager (bundle context))
    && maybe True (<= generation context) (annotation generationKey item >>= readInt)

nameOf :: Value -> Maybe Text
nameOf item = textField "name" (metadataOf item)

removeDashboards :: Context -> IO ()
removeDashboards context = do
  items <- listed context "dashboard.grafana.app/v1" "dashboards"
  let declared = Set.fromList (map dashboardUid (dashboards (bundle context)))
  forM_ items $ \item -> forM_ (nameOf item) $ \uid ->
    when (uid `Set.notMember` declared && removable context item) $ do
      logLine ("Removing the dashboard " <> Text.unpack uid <> ", which is no longer declared.")
      remove (api context) (collection "dashboard.grafana.app/v1" "dashboards" <> "/" <> uid)

-- | Removes the folders that are no longer declared, from the innermost; a
-- folder that holds what was made by hand stays, released, in its place: at
-- the top level it would lose the permissions that it inherits.
removeFolders :: Context -> IO ()
removeFolders context = do
  items <- listed context "folder.grafana.app/v1" "folders"
  let declared = Set.fromList (map folderUid (folders (bundle context)))
      stale = [item | item <- items, maybe False (`Set.notMember` declared) (nameOf item), removable context item]
      base = collection "folder.grafana.app/v1" "folders"
      contents uid = do
        counts <- expect (api context) "GET" (base <> "/" <> uid <> "/counts") Nothing
        pure $ case field "counts" counts of
          Just (Array values) -> sum [n | value <- Vector.toList values, Just (Number n) <- [field "count" value]]
          _ -> 0
      sweep [] = pure []
      sweep remaining = do
        results <- forM remaining $ \item -> do
          let uid = fromMaybe "" (nameOf item)
          held <- contents uid
          if held == 0
            then do
              logLine ("Removing the folder " <> Text.unpack uid <> ", which is no longer declared.")
              remove (api context) (base <> "/" <> uid)
              pure Nothing
            else pure (Just item)
        let left = [item | Just item <- results]
        if length left == length remaining then pure left else sweep left
  left <- sweep stale
  forM_ left $ \item -> forM_ (nameOf item) $ \uid -> retrying [409, 412] 3 $ do
    logLine ("Releasing the folder " <> Text.unpack uid <> ", which is no longer declared but holds what was made by hand.")
    found (api context) (base <> "/" <> uid)
      >>= mapM_
        ( \current ->
            expect (api context) "PUT" (base <> "/" <> uid) (Just (setField "metadata" (setField "labels" (Object (without [rootLabel] (labelsOf current))) (setField "annotations" (Object (without (filter (/= folderKey) ours) (annotationsOf current))) (metadataOf current))) current))
        )

-- The record on the root folder --------------------------------------------

rootPath :: Context -> Text
rootPath context = collection "folder.grafana.app/v1" "folders" <> "/" <> manager (bundle context)

readManaged :: Context -> IO Managed
readManaged context = do
  root <- found (api context) (rootPath context)
  pure $ case root >>= annotation managedKey >>= Aeson.decodeStrict . Text.encodeUtf8 of
    Just managed -> managed
    Nothing -> Managed Set.empty Set.empty Set.empty False Set.empty Set.empty Map.empty Set.empty Set.empty

writeManaged :: Context -> Managed -> IO ()
writeManaged context managed = retrying [409, 412] 3 $ do
  root <- maybe (throwIO (ApiError "GET" (rootPath context) 404 "")) pure =<< found (api context) (rootPath context)
  let text = Text.decodeUtf8 (LBS.toStrict (Aeson.encode managed))
  unless (annotation managedKey root == Just text) $
    () <$ expect (api context) "PUT" (rootPath context) (Just (setField "metadata" (setField "annotations" (Object (KeyMap.insert (Key.fromText managedKey) (String text) (annotationsOf root))) (metadataOf root)) root))

-- Alerting, plugins and correlations ---------------------------------------

provisioning :: Text -> Text
provisioning path = "/api/v1/provisioning/" <> path

escapePath :: Text -> Text
escapePath = Text.concatMap (\c -> if c `elem` ("/?#%& " :: String) then Text.pack ('%' : hex c) else Text.singleton c)
  where
    hex c = let n = fromEnum c in [digits !! (n `div` 16), digits !! (n `mod` 16)]
    digits = "0123456789ABCDEF"

withSecretsOf :: Context -> Value -> IO Value
withSecretsOf context = withSecrets (readSecret context)

readSecret :: Context -> Text -> IO Text
readSecret context name' = Text.decodeUtf8 . LBS.toStrict <$> LBS.readFile (credentials (settings context) <> "/" <> Text.unpack name')

-- | Whoever sees the root folder can read it, so a secret counts by its
-- credential's name alone. A changed one restarts the provisioner, which
-- writes it again.
declarationDigest :: Value -> Text
declarationDigest = digestOf . canonical

-- | Writes a resource when its declaration changed, or when Grafana lacks it,
-- holds other values, or holds secrets that a start writes again. Grafana
-- adds values of its own, among which a setting that the declaration dropped
-- would go unnoticed.
needs :: Context -> Managed -> Value -> Value -> Maybe Value -> Bool
needs context before declaration desired held = case held of
  Nothing -> True
  Just actual ->
    declarationDigest declaration `Set.notMember` digests before
      || not (covers desired actual)
      || (refreshSecrets context && not (null (secretNames desired)))

syncTemplates :: Context -> Managed -> IO ()
syncTemplates context before = forM_ (templates (bundle context)) $ \template -> do
  let name' = fromMaybe "" (textField "name" template)
      path = provisioning ("templates/" <> escapePath name')
      desired = object ["template" .= field "template" template]
  held <- found (api context) path
  when (needs context before template desired held) $ () <$ expect (api context) "PUT" path (Just desired)

syncContactPoints :: Context -> Managed -> IO ()
syncContactPoints context before = do
  held <- expect (api context) "GET" (provisioning "contact-points") Nothing
  let existing = case held of
        Array values -> Map.fromList [(uid, value) | value <- Vector.toList values, Just uid <- [textField "uid" value]]
        _ -> Map.empty
  forM_ (contactPoints (bundle context)) $ \point -> do
    let uid = fromMaybe "" (textField "uid" point)
        current = Map.lookup uid existing
    when (needs context before point point current) $ do
      body' <- withSecretsOf context point
      case current of
        Nothing -> () <$ expect (api context) "POST" (provisioning "contact-points") (Just body')
        Just _ -> () <$ expect (api context) "PUT" (provisioning ("contact-points/" <> escapePath uid)) (Just body')

syncMuteTimings :: Context -> Managed -> IO ()
syncMuteTimings context before = forM_ (muteTimings (bundle context)) $ \timing -> do
  let name' = fromMaybe "" (textField "name" timing)
      path = provisioning ("mute-timings/" <> escapePath name')
  held <- found (api context) path
  when (needs context before timing timing held) $ case held of
    Nothing -> () <$ expect (api context) "POST" (provisioning "mute-timings") (Just timing)
    Just _ -> () <$ expect (api context) "PUT" path (Just timing)

syncPolicies :: Context -> IO ()
syncPolicies context = forM_ (policies (bundle context)) $ \tree -> do
  held <- found (api context) (provisioning "policies")
  when (fmap policy held /= Just (policy tree)) $
    () <$ expect (api context) "PUT" (provisioning "policies") (Just tree)
  where
    -- Grafana adds provenance and can omit empty route fields. Compare
    -- both ways so removing a child route or matcher replaces the tree.
    policy (Object fields) =
      Object (KeyMap.mapWithKey children (KeyMap.filter present (KeyMap.delete "provenance" fields)))
    policy value = value
    children "routes" (Array routes) = Array (Vector.map policy routes)
    children _ value = value
    present value = value `notElem` [Null, Bool False, Array mempty, Object mempty, String ""]

ruleGroupPath :: (Text, Text) -> Text
ruleGroupPath (folderUid', group) = provisioning ("folder/" <> escapePath folderUid' <> "/rule-groups/" <> escapePath group)

ruleGroupKey :: Value -> (Text, Text)
ruleGroupKey group = (fromMaybe "" (textField "folderUid" group), fromMaybe "" (textField "group" group))

syncRuleGroups :: Context -> Managed -> IO ()
syncRuleGroups context before = forM_ (ruleGroups (bundle context)) $ \group -> do
  let path = ruleGroupPath (ruleGroupKey group)
      desired = fromMaybe Null (field "body" group)
  held <- found (api context) path
  when (needs context before group desired held) $ () <$ expect (api context) "PUT" path (Just desired)

pluginPath :: Text -> Text
pluginPath id' = "/api/plugins/" <> escapePath id' <> "/settings"

-- | Grafana keeps each secret of a plugin that an update leaves out, and takes
-- an empty one as none.
clearingSecretsOf :: Value -> Value -> Value
clearingSecretsOf held update = setField "secureJsonData" (Object (KeyMap.union (fieldsOf "secureJsonData" update) (String "" <$ fieldsOf "secureJsonFields" held))) update

-- | Grafana ignores an update to settings without fields, and keeps those it
-- holds.
clearingSettingsOf :: Value -> Value -> Value
clearingSettingsOf held update
  | field "jsonData" update `elem` [Nothing, Just Null, Just (Object mempty)] = setField "jsonData" (Object (Null <$ fieldsOf "jsonData" held)) update
  | otherwise = update

fieldsOf :: Text -> Value -> KeyMap.KeyMap Value
fieldsOf name' value = case field name' value of
  Just (Object values) -> values
  _ -> KeyMap.empty

syncPlugins :: Context -> Managed -> IO ()
syncPlugins context before = forM_ (plugins (bundle context)) $ \plugin -> do
  let path = pluginPath (fromMaybe "" (textField "id" plugin))
      desired = fromMaybe Null (field "body" plugin)
  held <- found (api context) path
  when (needs context before plugin (dropFields ["secureJsonData"] desired) held || (refreshSecrets context && not (null (secretNames desired)))) $ do
    let current = fromMaybe Null held
    body' <- withSecretsOf context desired
    () <$ expect (api context) "POST" path (Just (clearingSecretsOf current (clearingSettingsOf current body')))

correlationKey :: Value -> (Text, Text)
correlationKey correlation = (fromMaybe "" (textField "sourceUID" correlation), declarationDigest correlation)

-- | Those of other declarations go first: they would keep the new ones out of
-- Grafana's quota.
removeCorrelations :: Context -> Managed -> IO ()
removeCorrelations context before =
  forM_ (Map.toList (correlationUids before `Map.withoutKeys` Set.fromList (map correlationKey (correlations (bundle context))))) $ \((sourceUid, _), uid) ->
    remove (api context) ("/api/datasources/uid/" <> escapePath sourceUid <> "/correlations/" <> uid)

-- | Correlations have uids that Grafana gives them: one that differs is
-- made anew. Gives the uid of each.
syncCorrelations :: Context -> Managed -> IO (Map (Text, Text) Text)
syncCorrelations context before = fmap Map.fromList . forM (correlations (bundle context)) $ \correlation -> do
  let key@(sourceUid, _) = correlationKey correlation
      desired = fromMaybe Null (field "body" correlation)
      base = "/api/datasources/uid/" <> escapePath sourceUid <> "/correlations"
      create = do
        created <- expect (api context) "POST" base (Just desired)
        maybe (fail "Grafana gave the correlation no uid") pure (field "result" created >>= textField "uid")
  case Map.lookup key (correlationUids before) of
    Nothing -> (key,) <$> create
    Just uid -> do
      held <- found (api context) (base <> "/" <> uid)
      if maybe False (covers desired) held
        then pure (key, uid)
        else do
          remove (api context) (base <> "/" <> uid)
          (key,) <$> create

-- Grafana prunes even with an empty provisioning directory on startup.
-- Keep the names here instead, so only a current pass can prune them.
reloadDatasources :: Context -> Managed -> Managed -> IO Managed
reloadDatasources context before declared = case datasources (settings context) of
  Nothing -> writeManaged context (unite before declared) >> pure declared
  Just (source', target) -> do
    content <- either fail pure . Aeson.eitherDecode =<< LBS.readFile source'
    let entries key = case field key content of
          Just (Array values) -> Vector.toList values
          _ -> []
        sources = entries "datasources"
        identity entry = object ["name" .= field "name" entry, "orgId" .= fromMaybe (Number 1) (field "orgId" entry)]
        wanted = Set.fromList (map identity sources)
        deletions = entries "deleteDatasources" ++ Set.toList (prunableDatasources before `Set.difference` wanted)
        now = declared {prunableDatasources = if boolField "prune" content then wanted else Set.empty}
        versioned = map (setField "version" (Number (fromIntegral (generation context)))) sources
        payload =
          setField "datasources" (toJSON versioned)
            . setField "deleteDatasources" (toJSON deletions)
            $ setField "prune" (Bool False) content
    writeManaged context (unite before now)
    file <- privateFile target
    write Atomic (Just 0o600) file (LBS.toStrict (Aeson.encode payload))
    -- Concurrent first inserts can hit Grafana's unique name constraint,
    -- reported as HTTP 500. A retry sees the winner's source as an update.
    let reload = expect (api context) "POST" "/api/admin/provisioning/datasources/reload" Nothing
    _ <- (if null deletions then retrying [500] 3 reload else reload) `finally` removeFile target
    pure now

-- | Withdraws the plugins that are no longer declared. Gives those that are
-- not installed: Grafana keeps their settings in its database, and refuses
-- requests for them until they are installed again.
removePlugins :: Context -> Managed -> Managed -> IO (Set Text)
removePlugins context before now = fmap (Set.fromList . catMaybes) . forM (Set.toList (pluginIds before `Set.difference` pluginIds now)) $ \id' ->
  found (api context) (pluginPath id') >>= \case
    Nothing -> pure (Just id')
    Just held -> do
      -- Grafana refuses to disable a plugin that enables itself.
      let enabled = boolField "autoEnabled" held
      Nothing <$ expect (api context) "POST" (pluginPath id') (Just (clearingSecretsOf held (object ["enabled" .= enabled, "pinned" .= enabled])))

removeAlerting :: Context -> Managed -> Managed -> IO ()
removeAlerting context before now = do
  let gone current previous = previous `Set.difference` current
  forM_ (gone (ruleGroupKeys now) (ruleGroupKeys before)) $ \key -> remove (api context) (ruleGroupPath key)
  when (policyTree before && not (policyTree now)) $ remove (api context) (provisioning "policies")
  forM_ (gone (muteTimingNames now) (muteTimingNames before)) $ \name' -> remove (api context) (provisioning ("mute-timings/" <> escapePath name'))
  forM_ (gone (contactPointUids now) (contactPointUids before)) $ \uid -> remove (api context) (provisioning ("contact-points/" <> escapePath uid))
  forM_ (gone (templateNames now) (templateNames before)) $ \name' -> remove (api context) (provisioning ("templates/" <> escapePath name'))

-- A pass ---------------------------------------------------------------------

declaredManaged :: Bundle -> Managed
declaredManaged b =
  Managed
    (named "name" templates)
    (named "uid" contactPoints)
    (named "name" muteTimings)
    (isJust (policies b))
    (Set.fromList (map ruleGroupKey (ruleGroups b)))
    (named "id" plugins)
    Map.empty
    Set.empty
    (Set.fromList (map declarationDigest (concat [templates b, contactPoints b, muteTimings b, ruleGroups b, plugins b])))
  where
    named key kinds = Set.fromList (mapMaybe (textField key) (kinds b))

data LostLease = LostLease deriving (Show)

instance Exception LostLease

data Outcome = Applied Int64 | Waiting Text | Unsettled Text | Standby

holdsLease :: Settings -> IO Bool
holdsLease settings' = case leasePath settings' of
  Nothing -> pure True
  Just path -> do
    lease <- Aeson.eitherDecodeFileStrict path >>= either fail pure
    now <- getPOSIXTime
    pure $ case field "until" lease of
      Just (Number expiry) ->
        field "version" lease == Just (Number 1)
          && field "held" lease == Just (Bool True)
          && toRational now < toRational expiry
      _ -> False

syncOrganizations :: Context -> IO ()
syncOrganizations context = do
  let desired = bundle context
      client = api context
      body name = Just (object ["name" .= name])
      list page = do
        response <- expect client "GET" ("/api/orgs?perpage=100&page=" <> showText page) Nothing
        case response of
          Array orgs -> do
            names <- traverse (maybe (fail "Missing organization name") pure . textField "name") (Vector.toList orgs)
            rest <- if Vector.length orgs < 100 then pure [] else list (page + 1)
            pure (names ++ rest)
          _ -> fail "Expected a list of Grafana organizations"
  forM_ (primaryOrganization desired) $ \name -> do
    current <- expect client "GET" "/api/orgs/1" Nothing
    unless (textField "name" current == Just name) $
      () <$ expect client "PUT" "/api/orgs/1" (body name)
  unless (Set.null (organizations desired)) $ do
    present <- Set.fromList <$> list (0 :: Int)
    forM_ (organizations desired `Set.difference` present) $ \name ->
      expect client "POST" "/api/orgs" (body name)

pass :: Settings -> Api -> Bundle -> Bool -> IO Outcome
pass settings' api' bundle' refresh = do
  standing' <- standing settings'
  leader <- holdsLease settings'
  case standing' of
    Behind why -> pure (Waiting why)
    Undecided why -> pure (Unsettled why)
    Current _ | not leader -> pure Standby
    Current generation' -> do
      user <- expect api' "GET" "/api/user" Nothing
      let stillCurrent = do
            now <- standing settings'
            case now of
              Current same | same == generation' -> do
                held <- holdsLease settings'
                unless held (throwIO LostLease)
              Current other -> throwIO (Superseded ("a declaration of generation " <> showText other <> " is current now"))
              Behind why -> throwIO (Superseded why)
              Undecided why -> throwIO (Undetermined why)
          context =
            Context
              { api = api' {beforeWrite = stillCurrent},
                bundle = bundle',
                generation = generation',
                me = fromMaybe "" (textField "uid" user),
                refreshSecrets = refresh,
                settings = settings'
              }
      syncOrganizations context
      forM_ (folders bundle') $ \f -> do
        current <- sync context (folderResource f)
        when current (syncPermissions context f)
      forM_ (dashboards bundle') (sync context . dashboardResource)
      before <- readManaged context
      let declared = declaredManaged bundle'
      managed <- reloadDatasources context before declared
      syncTemplates context before
      syncContactPoints context before
      syncMuteTimings context before
      syncPolicies context
      syncRuleGroups context before
      syncPlugins context before
      removeCorrelations context before
      correlated <- syncCorrelations context before
      let now = managed {correlationUids = correlated}
          both = (unite before now) {digests = digests now}
      writeManaged context both
      absent <- removePlugins context both now
      removeAlerting context both now
      writeManaged context now {pluginIds = Set.union absent (pluginIds now)}
      removeDashboards context
      removeFolders context
      stillCurrent
      pure (Applied generation')

writeMetrics :: Settings -> [(Text, Int64)] -> IO ()
writeMetrics settings' values = forM_ (metrics settings') $ \path -> do
  let line (metric, value) = "# TYPE idr_grafana_provision_" <> metric <> " gauge\nidr_grafana_provision_" <> metric <> " " <> showText value <> "\n"
  file <- privateFile path
  write Atomic (Just 0o644) file (Text.encodeUtf8 (Text.concat (map line values)))

-- | Applies the bundle now, and with `once` unset every `interval` seconds.
-- A start first waits up to a minute for the mesh to tell whether the
-- service follows this declaration, as it does within seconds of a start or
-- a deployment; systemd hears that the provisioner is ready after its first
-- pass, also one that could not tell, which a deployment then need not wait
-- for. A first pass that fails ends the program with an error.
run :: Settings -> IO ()
run settings' = do
  bundle' <- either fail pure . Aeson.eitherDecode =<< LBS.readFile (bundlePath settings')
  api' <- connect (url settings') (host settings') (keyPath settings')
  let loop first' refresh lastSuccess backoff = do
        result <- try (pass settings' api' bundle' refresh)
        now <- floor <$> getPOSIXTime
        let report status = writeMetrics settings' (status ++ maybe [] (\at -> [("last_success_timestamp_seconds", at)]) lastSuccess)
            standby = do
              report [("current", 1), ("success", 1)]
              pure (lastSuccess, 3, 2)
            behind = do
              report [("current", 0), ("success", 1)]
              pure (lastSuccess, 15, 2)
            undecided why = do
              logLine ("The mesh cannot tell yet whether the service follows this declaration: " <> Text.unpack why)
              report [("success", 0)]
              pure (lastSuccess, backoff, min 30 (backoff * 2))
        (success, delay, nextBackoff) <- case result of
          Right (Applied generation') -> do
            writeMetrics settings' [("current", 1), ("generation", generation'), ("success", 1), ("last_success_timestamp_seconds", now)]
            pure (Just now, interval settings', 2)
          -- The service may follow this declaration soon, as after a
          -- deployment, which the mesh stores within seconds.
          Right Standby -> standby
          Right (Waiting why) -> do
            logLine ("Applying nothing: " <> Text.unpack why)
            behind
          Right (Unsettled why) -> undecided why
          Left problem
            | Just LostLease <- fromException problem -> standby
            | Just (Superseded why) <- fromException problem -> do
                logLine ("Stopped the pass: " <> Text.unpack why)
                behind
            | Just (Undetermined why) <- fromException problem -> undecided why
            | otherwise -> do
                logLine ("The pass failed: " <> describe (problem :: SomeException))
                report [("success", 0)]
                when (first' || once settings') exitFailure
                pure (lastSuccess, interval settings', 2)
        when first' (() <$ notifyReady)
        unless (once settings') $ do
          threadDelay (delay * 1000000)
          let pending = case result of
                Right (Applied _) -> False
                Right Standby -> True
                Right (Waiting _) -> True
                Left problem | Just LostLease <- fromException problem -> True
                _ -> refresh
          loop False pending success nextBackoff
      settle :: Int -> IO ()
      settle seconds = do
        standing' <- standing settings'
        case standing' of
          Current _ -> pure ()
          _ | seconds > 0 -> threadDelay 2000000 >> settle (seconds - 2)
          _ -> pure ()
  settle 60
  loop True True Nothing 2
