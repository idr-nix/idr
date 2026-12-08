{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}

-- The cluster, through Ceph's command line: what it
-- has, and the commands of each step.
module IDR.Ceph.Apply.Cluster
  ( observe,
    accepted,
    accept,
    observeServices,
    execute,
  )
where

import Control.Exception (finally)
import Control.Monad (forM, forM_, unless, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson (FromJSON, Value (..), eitherDecodeStrict', encode, object, toJSON, (.=))
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither, withArray, withObject, (.!=), (.:), (.:?))
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.List (sortOn)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Data.Scientific (floatingOrInteger)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Ceph.Apply.Declared
import IDR.Ceph.Apply.Plan
import IDR.Ceph.Command (command, output, perform)
import IDR.Ceph.Types
import IDR.Common.File (Durability (..), privateFile, removeIfExists, write)
import IDR.Common.Log (describe, trySync)
import IDR.Common.Process (filterBytes)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (..), withBinaryFile)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import System.Timeout (timeout)

-- As the monitors' own entity, so that the administrator's key is declared
-- like any other. A program gives up when it finds no monitor.
arguments :: Declared -> [String]
arguments declared = ["-c", conf declared, "--name", "mon.", "--keyring", keyring declared, "--client-mount-timeout=20"]

-- As the administrator, for the programs that use the cluster's pools.
administrator :: Declared -> [String]
administrator declared = ["-c", conf declared, "--name", "client.admin", "--keyring", adminKeyring declared, "--client-mount-timeout=20"]

-- A command's answer as JSON.
ask :: (FromJSON a) => Declared -> [String] -> IO a
ask declared words' = do
  shown <- output "ceph" (arguments declared ++ words' ++ ["--format", "json"])
  either (fail . (("ceph " ++ unwords words' ++ ": ") ++)) pure (eitherDecodeStrict' shown)

tell :: Declared -> [String] -> IO ()
tell declared words' = perform "ceph" (arguments declared ++ words')

-- The same as the administrator, for what the managers do.
askAdmin :: (FromJSON a) => Declared -> [String] -> IO a
askAdmin declared words' = do
  shown <- output "ceph" (administrator declared ++ words' ++ ["--format", "json"])
  either (fail . (("ceph " ++ unwords words' ++ ": ") ++)) pure (eitherDecodeStrict' shown)

tellAdmin :: Declared -> [String] -> IO ()
tellAdmin declared words' = perform "ceph" (administrator declared ++ words')

-- The same for RBD's own command.
askRbd :: (FromJSON a) => Declared -> [String] -> IO a
askRbd declared words' = do
  shown <- output "rbd" (administrator declared ++ words' ++ ["--format", "json"])
  either (fail . (("rbd " ++ unwords words' ++ ": ") ++)) pure (eitherDecodeStrict' shown)

tellRbd :: Declared -> [String] -> IO ()
tellRbd declared words' = perform "rbd" (administrator declared ++ words')

-- The same for the RADOS gateway's administration, which answers in JSON.
askGateway :: (FromJSON a) => Declared -> [String] -> IO a
askGateway declared words' = do
  shown <- output "radosgw-admin" (administrator declared ++ words')
  either (fail . (("radosgw-admin " ++ unwords words' ++ ": ") ++)) pure (eitherDecodeStrict' shown)

tellGateway :: Declared -> [String] -> IO ()
tellGateway declared words' = perform "radosgw-admin" (administrator declared ++ words')

-- The same for a list that the gateway has not begun: it tells that it
-- lacks one as "no such file", with nothing else.
askGatewayList :: (FromJSON a) => a -> Declared -> [String] -> IO a
askGatewayList none declared words' = do
  (status, shown, errors) <- command "radosgw-admin" (administrator declared ++ words')
  case status of
    ExitSuccess -> either (fail . (("radosgw-admin " ++ unwords words' ++ ": ") ++)) pure (eitherDecodeStrict' shown)
    ExitFailure 2 -> pure none
    _ -> fail ("radosgw-admin " ++ unwords words' ++ " failed: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient (errors <> shown))))

parsed :: String -> (Value -> Parser a) -> Value -> IO a
parsed what parser = either (fail . ((what ++ ": ") ++)) pure . parseEither parser

-- Names that the programs would not write themselves are left alone.
names :: [Text] -> [Name]
names = mapMaybe parseName

observe :: Declared -> IO Observed
observe declared = do
  entities' <- ask declared ["auth", "ls"] >>= parsed "auth ls" (withObject "auth" (\o -> o .: "auth_dump" >>= mapM entity))
  config' <- ask declared ["config", "dump"] >>= parsed "config dump" (withArray "options" (mapM option . toList))
  -- What Ceph itself makes of each declared value, where it knows the
  -- option: asked of its own program, without the cluster.
  normal' <- fmap concat . forM [(section, name, v) | (section, set') <- M.toList (config declared), (name, v) <- M.toList set'] $ \(section, name, v) -> do
    (status, shown, _) <- command "ceph-conf" ["--conf", "/dev/null", "--no-mon-config", "--" ++ text name ++ "=" ++ T.unpack v, "--show-config-value", text name]
    let written = T.strip (TE.decodeUtf8Lenient shown)
    pure [((section, name), written) | status == ExitSuccess, not (T.null written), not ("failed to get" `T.isPrefixOf` written)]
  (enabled', always) <- ask declared ["mgr", "module", "ls"] >>= parsed "mgr module ls" modules'
  pools' <- ask declared ["osd", "pool", "ls", "detail"] >>= parsed "osd pool ls" (withArray "pools" (mapM poolEntry . toList))
  rules' <- ask declared ["osd", "crush", "rule", "dump"] >>= parsed "osd crush rule dump" (withArray "rules" (mapM rule . toList))
  (slots', required) <- ask declared ["osd", "dump"] >>= parsed "osd dump" (withObject "osd map" (\o -> (,) <$> (o .: "osds" >>= mapM slot) <*> o .:? "require_osd_release" .!= ""))
  classes <- ask declared ["osd", "tree"] >>= parsed "osd tree" (withObject "tree" (\o -> o .: "nodes" >>= fmap concat . mapM device . (toList :: [Value] -> [Value])))
  listed <- names <$> ask declared ["osd", "erasure-code-profile", "ls"]
  profiles' <- forM (filter (`M.member` profiles declared) listed) $ \name -> (,) name <$> ask declared ["osd", "erasure-code-profile", "get", text name]
  running <- ask declared ["versions"] >>= parsed "versions" (withObject "versions" (\o -> M.keys <$> (o .:? "osd" .!= (M.empty :: M.Map Text Integer))))
  own <- T.strip . TE.decodeUtf8Lenient <$> output "ceph" ["--version"]
  (members', voting') <- ask declared ["mon", "dump"] >>= parsed "mon dump" monitors
  let declaredPools = [(name, found) | (raw, found) <- pools', Just name <- [parseName raw]]
      existing = M.fromList [(name, found) | (raw, found) <- pools', Just name <- [parsePoolName raw], M.member name (existingPoolProperties declared)]
      poolNames = M.fromList [(number, name) | (name, found) <- declaredPools, Just (Number n) <- [KM.lookup "pool_id" found], Right number <- [floatingOrInteger n :: Either Double Integer]]
  filesystems' <- ask declared ["fs", "dump"] >>= parsed "fs dump" (withObject "filesystems" (\o -> o .: "filesystems" >>= mapM (filesystem poolNames)))
  pure
    Observed
      { entities = M.fromList [(name, e) | (_, Just name, e) <- entities'],
        strangers = [raw | (raw, Nothing, _) <- entities'],
        unobserved =
          ["a filesystem has a name that no declaration can have, and is left as it is" | (Nothing, _) <- take 1 [f | f@(Nothing, _) <- filesystems']]
            -- Ceph makes such a pool when it first needs it.
            ++ ["the pool " ++ T.unpack (poolNameText name) ++ " is not there yet for its declared properties" | name <- M.keys (existingPoolProperties declared `M.difference` existing)],
        usersKnown = False,
        accountsFound = M.empty,
        rolesFound = M.empty,
        bucketsFound = M.empty,
        normalOptions = M.fromList normal',
        options = M.fromList [((section, name), v) | (Just section, Just name, v) <- config'],
        enabled = names enabled',
        alwaysOn = names always,
        poolsFound = M.fromList declaredPools,
        existingPoolsFound = existing,
        rules = M.fromList rules',
        -- A slot that was destroyed for its disk's replacement is free for
        -- the OSD that is declared with its number.
        slots = M.fromList [(name, uuid) | (Just name, uuid, _, False) <- slots'],
        slotStates = M.fromList [(name, state) | (Just name, _, state, False) <- slots'],
        slotClasses = M.fromList [(name, class') | (Just name, class') <- classes],
        profilesFound = M.fromList profiles',
        requiredRelease = required,
        osdVersions = running,
        ownVersion = own,
        groupsFound = M.empty,
        subvolumesFound = M.empty,
        filesystemsFound = M.fromList [(name, mounted) | (Just name, mounted) <- filesystems'],
        namespacesFound = M.empty,
        imagesFound = M.empty,
        snapshotsFound = M.empty,
        poolMirrorsFound = M.empty,
        imageMirrorsFound = M.empty,
        fsMirrorsKnown = [],
        fsMirrorsFound = M.empty,
        gatewayUsers = M.empty,
        siteFound = Nothing,
        rostersFound = M.empty,
        rostersKnown = const False,
        boardFound = Nothing,
        gatewayPools = any (\(_, found) -> KM.lookup "pool_name" found == Just (String ".rgw.root")) pools',
        members = names members',
        voting = names voting'
      }
  where
    entity = withObject "entity" $ \o -> do
      name <- o .: "entity"
      key' <- o .:? "key" .!= ""
      caps' <- o .:? "caps" .!= M.empty
      pure (name, parseName name, (key', caps'))
    option = withObject "option" $ \o -> do
      section <- o .: "section"
      mask <- o .:? "mask" .!= ""
      name <- o .: "name"
      found <- o .: "value"
      pure (parseName (if T.null mask then section else section <> "/" <> mask), parseName name, found :: Text)
    modules' = withObject "modules" $ \o -> (,) <$> o .: "enabled_modules" <*> o .:? "always_on_modules" .!= []
    poolEntry = withObject "pool" $ \o -> do
      name <- o .: "pool_name"
      pure (name :: Text, o)
    rule = withObject "rule" $ \o -> (,) <$> o .: "rule_id" <*> o .: "rule_name"
    slot = withObject "osd" $ \o -> do
      number <- o .: "osd" :: Parser Integer
      uuid <- o .: "uuid"
      placed <- o .:? "in" .!= (1 :: Integer)
      up <- o .:? "up" .!= (0 :: Integer)
      states <- o .:? "state" .!= ([] :: [Text])
      pure (parseName (T.pack (show number)), uuid :: Text, (placed /= 0, up /= 0), "destroyed" `elem` states)
    device = withObject "node" $ \o -> do
      kind' <- o .:? "type" .!= ("" :: Text)
      number <- o .:? "id" .!= (-1 :: Integer)
      -- An OSD in the tree without a class has none, as after a change of
      -- its class that was cut short between taking and giving one.
      class' <- o .:? "device_class" .!= ("" :: Text)
      pure [(parseName (T.pack (show number)), class') | kind' == "osd"]
    filesystem poolNames = withObject "filesystem" $ \o -> do
      mdsmap <- o .: "mdsmap"
      name <- mdsmap .: "fs_name"
      flags <- mdsmap .:? "flags_state" .!= KM.empty
      -- A filesystem that is down has no ranks.
      ranks <- mdsmap .:? "max_mds" .!= (1 :: Integer)
      let joins = ranks > 0
      refuses <- flags .:? "refuse_client_session" .!= False
      dataPools' <- mdsmap .:? "data_pools" .!= []
      servers <- mdsmap .:? "info" .!= (M.empty :: M.Map Text Value)
      states <- mapM (withObject "metadata server" (\m -> m .:? "state" .!= "")) (M.elems servers)
      metadata <- mdsmap .:? "metadata_pool"
      pure (parseName name, Mounted joins refuses (mapMaybe (`M.lookup` poolNames) dataPools') mdsmap (("up:active" :: Text) `elem` states) (metadata >>= (`M.lookup` poolNames)))
    monitors = withObject "monitor map" $ \o -> do
      listed <- o .: "mons" >>= mapM (withObject "monitor" (\m -> (,) <$> m .: "rank" <*> m .: "name"))
      quorum <- o .:? "quorum" .!= []
      pure (map snd listed, [name | (rank, name) <- listed, (rank :: Integer) `elem` quorum])

-- What the cluster has of RBD and of the RADOS gateway, which their own
-- programs tell, as the administrator: asked once the cluster's entities are
-- as declared, the administrator's key among them.
observeServices :: Declared -> Observed -> IO Observed
observeServices declared observed = do
  -- RBD's state of the declared pools that exist.
  let rbdPools = filter (`M.member` poolsFound observed) (M.keys (rbd declared))
  rbdTold <- forM rbdPools $ \pool -> fmap (either (Left . (("RBD of " ++ text pool ++ ": ") ++) . describe) Right) . trySync $ do
    spaces <- names <$> (askRbd declared ["namespace", "ls", text pool] >>= parsed "rbd namespace ls" (withArray "namespaces" (mapM (withObject "namespace" (.: "name")) . toList)))
    listed <- forM (Nothing : map Just spaces) $ \space -> do
      found <- askRbd declared ["ls", "--long", text pool ++ maybe "" (("/" ++) . text) space] >>= parsed "rbd ls" (withArray "images" (mapM image . toList))
      pure [((pool, space, name), bytes) | (Just name, Nothing, bytes) <- found]
    let have = concat listed
    -- The snapshots of the images that declare some.
    snapshots <- forM [i | Just declared' <- [M.lookup pool (rbd declared)], i <- images declared', not (null (imageSnapshots i)), (pool, imageNamespace i, imageName i) `elem` map fst have] $ \i -> do
      told <- askRbd declared ["snap", "ls", text pool ++ "/" ++ maybe "" ((++ "/") . text) (imageNamespace i) ++ text (imageName i)] >>= parsed "rbd snap ls" (withArray "snapshots" (mapM taken . toList))
      pure ((pool, imageNamespace i, imageName i), M.fromList [(name, guarded) | (Just name, guarded) <- told])
    -- The pool's mirroring, when declared, and that of its images.
    let declaredPool = M.lookup pool (rbd declared)
    mirror <- forM (declaredPool >>= poolMirroring) $ \_ -> do
      told <- askRbd declared ["mirror", "pool", "info", text pool] >>= parsed "rbd mirror pool info" (withObject "mirroring" (\o -> (,) <$> o .: "mode" <*> (o .:? "peers" .!= [] >>= mapM (withObject "peer" (\p -> (,,,) <$> p .: "site_name" <*> p .: "uuid" <*> p .: "client_name" <*> p .: "direction")))))
      -- A peer that only takes images is one that the other cluster's RBD
      -- mirror registers itself, by pulling from this pool: not declared here.
      pure (fst told, M.fromList [(site, (uuid, client, direction)) | (site', uuid, client, direction) <- snd told, direction /= ("tx-only" :: Text), Just site <- [parseName site']])
    mirrored <- fmap concat . forM [i | Just declared' <- [declaredPool], isJust (poolMirroring declared'), i <- images declared', isJust (imageMirroring i), (pool, imageNamespace i, imageName i) `elem` map fst have] $ \i -> do
      let at = (pool, imageNamespace i, imageName i)
      told <- askRbd declared ["info", text pool ++ "/" ++ maybe "" ((++ "/") . text) (imageNamespace i) ++ text (imageName i)] >>= parsed "rbd info" (withObject "image" (\o -> o .:? "mirroring" >>= maybe (pure Nothing) (withObject "mirroring" (\m -> fmap Just ((,) <$> m .: "mode" <*> m .: "state")))))
      pure [(at, mode) | Just (mode, state) <- [told], state == ("enabled" :: Text)]
    pure (pool, spaces, have, snapshots, mirror, mirrored)
  -- The subvolumes of the declared filesystems that a metadata server
  -- serves: the managers ask it, and would wait long without one.
  wanted <- pure [(name, fs) | (name, fs) <- M.toList (filesystems declared), not (null (subvolumeGroups fs) && null (subvolumes fs)), maybe False served (M.lookup name (filesystemsFound observed))]
  -- A manager answers them.
  managed' <- ask declared ["mgr", "stat"] >>= parsed "mgr stat" (withObject "managers" (\o -> o .:? "available" .!= False))
  let asked = if managed' then wanted else []
      -- What waits for a metadata server or a manager is told, and tried again.
      waiting = ["subvolumes of " ++ text name ++ ": no metadata server or manager serves them yet" | (name, fs) <- M.toList (filesystems declared), not (null (subvolumeGroups fs) && null (subvolumes fs)), Just mounted <- [M.lookup name (filesystemsFound observed)], joinable mounted, name `notElem` map fst asked]
      named = withArray "names" (mapM (withObject "entry" (.: "name")) . toList)
  volumesTold <- forM asked $ \(name, fs) -> fmap (either (Left . (("subvolumes of " ++ text name ++ ": ") ++) . describe) Right) . trySync $ do
    groups <- names <$> (askAdmin declared ["fs", "subvolumegroup", "ls", text name] >>= parsed "fs subvolumegroup ls" named)
    found <- forM (Nothing : map Just (filter (`elem` groups) (subvolumeGroups fs))) $ \group -> do
      let within = maybe [] (\g -> ["--group_name", text g]) group
      present <- names <$> (askAdmin declared (["fs", "subvolume", "ls", text name] ++ within) >>= parsed "fs subvolume ls" named)
      forM [s | s <- subvolumes fs, subvolumeGroup s == group, subvolumeName s `elem` present] $ \subvolume -> do
        bytes <- askAdmin declared (["fs", "subvolume", "info", text name, text (subvolumeName subvolume)] ++ within) >>= parsed "fs subvolume info" (withObject "subvolume" (.:? "bytes_quota"))
        -- Without a limit, Ceph says "infinite".
        let size' = case bytes of
              Just (Number n) | Right whole <- (floatingOrInteger n :: Either Double Integer) -> Just whole
              _ -> Nothing
        pure ((name, group, subvolumeName subvolume), size')
    pure (name, groups, concat found)
  -- The gateways' realm, zone group and zone, when the declaration has them.
  siteTold <- fmap (either (Left . ("gateway realm: " ++) . describe) Right) . trySync $ forM (rgwSite declared) $ \site -> do
    realms <- askGateway declared ["realm", "list"] >>= parsed "realm list" (withObject "realms" (\o -> o .:? "realms" .!= []))
    groups <- askGateway declared ["zonegroup", "list"] >>= parsed "zonegroup list" (withObject "zone groups" (\o -> o .:? "zonegroups" .!= []))
    zones <- askGateway declared ["zone", "list"] >>= parsed "zone list" (withObject "zones" (\o -> o .:? "zones" .!= []))
    group <- if nameText (zonegroup site) `elem` groups then Just <$> askGateway declared ["zonegroup", "get", "--rgw-zonegroup", text (zonegroup site)] else pure Nothing
    zone' <- if nameText (zone site) `elem` zones then Just <$> askGateway declared ["zone", "get", "--rgw-zone", text (zone site)] else pure Nothing
    stamp <- M.lookup siteNote <$> (ask declared ["config-key", "dump", T.unpack siteNote] :: IO (M.Map Text Text))
    held <- if nameText (siteRealm site) `elem` realms then askGateway declared ["realm", "get", "--rgw-realm", text (siteRealm site)] >>= parsed "realm get" (withObject "realm" (\o -> o .:? "id")) else pure Nothing
    pure (SiteFound realms groups zones group zone' stamp held)
  -- A zone that is not the realm's master takes users, accounts and roles
  -- from the master: they are left to it.
  let secondary = maybe False (isJust . siteMaster) (rgwSite declared)
  -- With a declared realm, its zone is there before the gateway's users,
  -- accounts and buckets are asked for: asking a gateway that has no zone
  -- makes it a default one, with pools of its own.
  let zoned = case (rgwSite declared, siteTold) of
        (Nothing, _) -> True
        (Just _, Right (Just found)) -> isJust (zoneNow found)
        _ -> False
      asked' = not secondary && zoned && (not (M.null (rgwUsers declared)) || gatewayPools observed)
  -- The gateway's users, once the gateway has pools or users are declared:
  -- asking makes its pools.
  accountsTold <-
    fmap (either (Left . ("gateway users: " ++) . describe) Right) . trySync $
      if asked'
        then do
          uids <- names <$> askGateway declared ["user", "list"]
          forM uids $ \uid -> (,) uid <$> (askGateway declared ["user", "info", "--uid", text uid] >>= parsed "user info" account)
        else pure []
  -- The declared accounts, the roles of those and of no account, and the
  -- managed policies of the users that are of an account.
  iamTold <-
    fmap (either (Left . ("gateway accounts and roles: " ++) . describe) Right) . trySync $
      if asked'
        then do
          ids <- askGatewayList [] declared ["account", "list"] :: IO [Text]
          held <- forM (filter (`elem` ids) (M.keys (rgwAccounts declared))) $ \account'' ->
            (,) account'' <$> (askGateway declared ["account", "get", "--account-id", T.unpack account''] >>= parsed "account get" accountFound)
          listed <- forM (Nothing : map (Just . fst) held) $ \account'' -> do
            found <- askGatewayList (Array mempty) declared (["role", "list"] ++ maybe [] (\i -> ["--account-id", T.unpack i]) account'') >>= parsed "role list" (withArray "roles" (mapM role . toList))
            pure [((account'', name), have) | (Just name, have) <- found]
          policies <- forM [uid | (uid, user) <- either (const []) id accountsTold, not (T.null (accountOf user))] $ \uid ->
            (,) (UserPolicies uid) <$> (askGateway declared ["user", "policy", "list", "attached", "--uid", text uid] >>= arnsOf)
          pure (held, concat listed, policies)
        else pure ([], [], [])
  -- The declared buckets that are there, with whether they keep versions
  -- and their policies, which the gateway keeps with each bucket.
  bucketsTold <-
    fmap (either (Left . ("gateway buckets: " ++) . describe) Right) . trySync $
      fmap concat . forM (if zoned then M.toList (rgwBuckets declared) else []) $ \(name, bucket) -> do
        let spec = T.unpack (bucketSpec name bucket)
        (status, shown, errors) <- command "radosgw-admin" (administrator declared ++ ["bucket", "stats", "--bucket", spec])
        if status /= ExitSuccess
          then
            if status == ExitFailure 2 || "No such" `T.isInfixOf` TE.decodeUtf8Lenient errors
              then pure []
              else fail ("radosgw-admin bucket stats " ++ spec ++ ": " ++ T.unpack (T.strip (TE.decodeUtf8Lenient errors)))
          else do
            (versions, instance') <- either fail pure (eitherDecodeStrict' shown >>= parseEither (withObject "bucket" (\o -> (,) <$> o .:? "versioning" .!= "off" <*> o .: "id")))
            metadata <- askGateway declared ["metadata", "get", "bucket.instance:" ++ spec ++ ":" ++ T.unpack instance'] >>= parsed "metadata get" (withObject "bucket" (\o -> o .: "data" >>= withObject "data" (\d -> d .:? "attrs" .!= [] >>= mapM (withObject "attribute" (\a -> (,) <$> a .: "key" <*> a .: "val")))))
            let policy = case lookup ("user.rgw.iam-policy" :: Text) metadata of
                  Just encoded | Right raw <- B64.decode (TE.encodeUtf8 encoded) -> Just (either (const (String (TE.decodeUtf8Lenient raw))) id (eitherDecodeStrict' (BC.takeWhile (/= '\0') raw)))
                  _ -> Nothing
            pure [(name, (versions, policy))]
  -- The snapshot schedules of the filesystems that a metadata server
  -- serves, once the managers have the module that keeps them.
  let wantedOf roster' = M.findWithDefault [] roster' (rosters declared)
      -- A declared entry without a start is any of its period.
      entryOf wanted' first second
        | (first <> " " <> second) `elem` wanted' = first <> " " <> second
        | first `elem` wanted' = first
        | otherwise = first <> " " <> second
      scheduled = [fs | SnapSchedules fs _ <- M.keys (rosters declared)]
      timed = [name | (name, mounted) <- M.toList (filesystemsFound observed), served mounted, managed', any ((== "snap_schedule") . nameText) (enabled observed)]
      untimed =
        ["snapshot schedules of " ++ text fs ++ ": no metadata server or manager serves them yet" | fs <- M.keys (filesystems declared), fs `elem` scheduled, fs `notElem` timed]
          ++ ["trash purge schedules: no manager serves them yet" | not managed', not (null [() | TrashPurge _ <- M.keys (rosters declared)])]
  schedulesTold <- forM timed $ \fs -> fmap (either (Left . (("snapshot schedules of " ++ text fs ++ ": ") ++) . describe) Right) . trySync $ do
    -- Every directory with schedules, one line for each schedule: the
    -- directory, the period and the retention. Without any, the command fails.
    (status, shown, errors) <- command "ceph" (administrator declared ++ ["fs", "snap-schedule", "list", "/", "--recursive", "--fs", text fs])
    let directory line = case T.splitOn " " line of
          fields | length fields >= 3 -> Just (T.intercalate " " (take (length fields - 2) fields))
          _ -> Nothing
    paths <-
      if status == ExitSuccess
        then pure (M.keys (M.fromList [(path, ()) | line <- T.lines (TE.decodeUtf8Lenient shown), Just path <- [directory line]]))
        else
          if "not found" `T.isInfixOf` TE.decodeUtf8Lenient errors
            then pure []
            else fail ("fs snap-schedule list: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient errors)))
    found <- forM paths $ \path -> do
      told <- askAdmin declared ["fs", "snap-schedule", "status", T.unpack path, "--fs", text fs] >>= parsed "fs snap-schedule status" (withArray "schedules" (mapM schedule . toList))
      let kept' = [T.pack (show count) <> unit | (_, _, _, held) <- take 1 told, unit <- ["n", "m", "h", "d", "w", "M", "y"], Just count <- [M.lookup unit held]]
      pure $
        [(SnapSchedules fs path, M.fromListWith (&&) [(entryOf (wantedOf (SnapSchedules fs path)) period start, active) | (period, start, active, _) <- told])]
          ++ [(SnapRetention fs path, M.singleton (T.concat kept') True) | not (null kept')]
    pure (fs, concat found)
  -- The mirroring of the declared filesystems that mirror, once the
  -- managers run the module that keeps it: whether each mirrors, its peers,
  -- and its mirrored directories.
  let mirroredFs = [name | (name, fs) <- M.toList (filesystems declared), isJust (fsMirroring fs), M.member name (filesystemsFound observed)]
      mirroring' = managed' && any ((== "mirroring") . nameText) (enabled observed)
  fsMirrorTold <- forM (if mirroring' then mirroredFs else []) $ \fs -> fmap (either (Left . (("mirroring of " ++ text fs ++ ": ") ++) . describe) Right) . trySync $ do
    (status, shown, errors) <- command "ceph" (administrator declared ++ ["fs", "snapshot", "mirror", "peer_list", text fs, "--format", "json"])
    if status /= ExitSuccess
      then
        if "not mirrored" `T.isInfixOf` TE.decodeUtf8Lenient errors
          then pure (fs, Nothing, [])
          else fail ("fs snapshot mirror peer_list: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient errors)))
      else do
        peers <- either fail pure (eitherDecodeStrict' shown) :: IO (M.Map Text Value)
        listed <- forM (M.toList peers) $ \(uuid, peer) -> parsed "fs snapshot mirror peer_list" (withObject "peer" (\p -> (,,,) <$> p .: "site_name" <*> pure uuid <*> p .: "client_name" <*> p .: "fs_name")) peer
        directories <- askAdmin declared ["fs", "snapshot", "mirror", "ls", text fs] :: IO [Text]
        pure (fs, Just (M.fromList [(site, (uuid, client, fs')) | (site', uuid, client, fs') <- listed, Just site <- [parseName site']]), directories)
  -- The schedules of the snapshots that RBD's mirrors take, as of the trash.
  mirrorScheduleTold <-
    if not managed'
      then pure (Right [])
      else fmap (either (Left . ("mirror snapshot schedules: " ++) . describe) Right) . trySync $ do
        listed <- askAdmin declared ["rbd", "mirror", "snapshot", "schedule", "list"] :: IO (M.Map Text Value)
        levels <- forM (M.elems listed) (parsed "rbd mirror snapshot schedule list" level)
        pure [(MirrorSchedules spec, M.fromList [(entryOf (wantedOf (MirrorSchedules spec)) interval start, True) | (interval, start) <- entries]) | (name, entries) <- levels, not (T.null name), let spec = if "/" `T.isInfixOf` name then name else name <> "/"]
  -- The schedules by which RBD empties the trash, of pools and namespaces.
  purgeTold <-
    if not managed'
      then pure (Right [])
      else fmap (either (Left . ("trash purge schedules: " ++) . describe) Right) . trySync $ do
        listed <- askAdmin declared ["rbd", "trash", "purge", "schedule", "list"] :: IO (M.Map Text Value)
        levels <- forM (M.elems listed) (parsed "rbd trash purge schedule list" level)
        -- One for all pools is not declared, and left.
        pure [(TrashPurge spec, M.fromList [(entryOf (wantedOf (TrashPurge spec)) interval start, True) | (interval, start) <- entries]) | (name, entries) <- levels, not (T.null name), let spec = if "/" `T.isInfixOf` name then name else name <> "/"]
  -- The dashboard's users and certificate, once the managers run it.
  let boarded = isJust (dashboard declared) && managed' && any ((== "dashboard") . nameText) (enabled observed)
  boardTold <- fmap (either (Left . ("dashboard: " ++) . describe) Right) . trySync $ case dashboard declared of
    Just board | boarded -> do
      users <- names <$> askAdmin declared ["dashboard", "ac-user-show"]
      accounts' <- forM users $ \user -> (,) user <$> (askAdmin declared ["dashboard", "ac-user-show", text user] >>= parsed "dashboard ac-user-show" boardAccount)
      -- The certificate and key that the dashboard keeps with the monitors.
      certified <- forM [("crt", dashboardCert board), ("key", dashboardKey board)] $ \(item, file) -> case file of
        Nothing -> pure True
        Just path -> do
          wanted' <- BS.readFile path
          (status, held, _) <- command "ceph" (arguments declared ++ ["config-key", "get", "mgr/dashboard/" ++ item])
          pure (status == ExitSuccess && BC.strip held == BC.strip wanted')
      pure (Just (M.fromList accounts', and certified))
    _ -> pure Nothing
  let rbdFound = [found | Right found <- rbdTold]
      volumes = [found | Right found <- volumesTold]
      accounts = either (const []) id accountsTold
      (enrolled, roles, attached) = either (const ([], [], [])) id iamTold
  pure
    observed
      { unobserved = unobserved observed ++ waiting ++ ["dashboard: no manager runs it yet" | isJust (dashboard declared), not boarded] ++ [failure | Left failure <- [boardTold]] ++ untimed ++ [failure | Left failure <- schedulesTold] ++ [failure | Left failure <- [purgeTold]] ++ [failure | Left failure <- [mirrorScheduleTold]] ++ [failure | Left failure <- fsMirrorTold] ++ ["mirroring of filesystems: no manager serves it yet" | not (null mirroredFs), not mirroring'] ++ [failure | Left failure <- rbdTold] ++ [failure | Left failure <- volumesTold] ++ [failure | Left failure <- [accountsTold]] ++ [failure | Left failure <- [iamTold]] ++ [failure | Left failure <- [bucketsTold]] ++ [failure | Left failure <- [siteTold]],
        usersKnown = zoned && either (const False) (const True) accountsTold && either (const False) (const True) iamTold,
        accountsFound = M.fromList enrolled,
        rolesFound = M.fromList roles,
        bucketsFound = M.fromList (either (const []) id bucketsTold),
        namespacesFound = M.fromList [(pool, spaces) | (pool, spaces, _, _, _, _) <- rbdFound],
        poolMirrorsFound = M.fromList [(pool, mirror) | (pool, _, _, _, Just mirror, _) <- rbdFound],
        imageMirrorsFound = M.fromList (concat [found | (_, _, _, _, _, found) <- rbdFound]),
        fsMirrorsKnown = [fs | Right (fs, _, _) <- fsMirrorTold],
        fsMirrorsFound = M.fromList [(fs, peers) | Right (fs, Just peers, _) <- fsMirrorTold],
        imagesFound = M.fromList (concat [found | (_, _, found, _, _, _) <- rbdFound]),
        snapshotsFound = M.fromList (concat [found | (_, _, _, found, _, _) <- rbdFound]),
        groupsFound = M.fromList [(name, groups) | (name, groups, _) <- volumes],
        subvolumesFound = M.fromList (concat [found | (_, _, found) <- volumes]),
        gatewayUsers = M.fromList accounts,
        siteFound = either (const Nothing) id siteTold,
        boardFound = either (const Nothing) id boardTold,
        rostersFound = M.fromList (concat [found | Right (_, found) <- schedulesTold] ++ either (const []) id purgeTold ++ either (const []) id mirrorScheduleTold ++ [(MirrorDirectories fs, M.fromList [(directory, True) | directory <- directories]) | Right (fs, Just _, directories) <- fsMirrorTold] ++ [(roster', M.fromList [(arn, True) | arn <- listed]) | (roster', listed) <- attached]),
        rostersKnown = \roster' -> case roster' of
          SnapSchedules fs _ -> fs `elem` [fs' | Right (fs', _) <- schedulesTold]
          SnapRetention fs _ -> fs `elem` [fs' | Right (fs', _) <- schedulesTold]
          TrashPurge _ -> managed' && either (const False) (const True) purgeTold
          MirrorSchedules _ -> managed' && either (const False) (const True) mirrorScheduleTold
          MirrorDirectories fs -> M.member fs (M.fromList [(fs', ()) | Right (fs', Just _, _) <- fsMirrorTold])
          UserPolicies _ -> zoned && either (const False) (const True) iamTold
      }
  where
    schedule = withObject "schedule" $ \o -> do
      active <- o .:? "active" .!= Bool True
      held <- o .:? "retention" .!= M.empty
      (,,,) <$> o .: "schedule" <*> o .:? "start" .!= "" <*> pure (active `notElem` [Bool False, Number 0]) <*> pure (held :: M.Map Text Integer)
    level = withObject "level" $ \o -> do
      entries <- o .:? "schedule" .!= [] >>= mapM (withObject "schedule" (\s -> (,) <$> s .: "interval" <*> s .:? "start_time" .!= ""))
      (,) <$> o .:? "name" .!= "" <*> pure (entries :: [(Text, Text)])
    boardAccount = withObject "dashboard user" $ \o ->
      BoardAccount <$> o .:? "password" .!= "" <*> o .:? "roles" .!= [] <*> o .:? "enabled" .!= True <*> o .:? "name" <*> o .:? "email"
    taken = withObject "snapshot" $ \o -> do
      name <- o .: "name"
      guarded <- o .:? "protected" .!= Bool False
      pure (parseName name, guarded `elem` [Bool True, String "true"])
    -- A snapshot is listed as its image.
    image = withObject "image" $ \o -> do
      name <- o .: "image"
      snapshot <- o .:? "snapshot" :: Parser (Maybe Text)
      bytes <- o .: "size"
      pure (parseName name, snapshot, bytes :: Integer)
    account = withObject "user" $ \o -> do
      keys <- o .:? "keys" .!= [] >>= mapM (withObject "key" (\k -> (,) <$> k .: "access_key" <*> k .: "secret_key"))
      halted <- o .:? "suspended" .!= (0 :: Integer)
      Account <$> o .:? "display_name" .!= "" <*> o .:? "email" .!= "" <*> o .:? "max_buckets" .!= 0 <*> pure (halted /= 0) <*> pure (M.fromList keys) <*> quota o "user_quota" <*> quota o "bucket_quota" <*> o .:? "account_id" .!= "" <*> ((== ("root" :: Text)) <$> o .:? "type" .!= "") <*> o .:? "system" .!= False
    accountFound = withObject "account" $ \o ->
      AccountFound <$> o .:? "name" .!= "" <*> o .:? "email" .!= "" <*> pure (M.fromList [(K.toText bound, count) | (bound, Number n) <- KM.toList o, "max_" `T.isPrefixOf` K.toText bound, Right count <- [floatingOrInteger n :: Either Double Integer]])
    -- A document that the gateway keeps as text.
    stored raw = either (const (String raw)) id (eitherDecodeStrict' (TE.encodeUtf8 raw)) :: Value
    role = withObject "role" $ \o -> do
      name <- o .: "RoleName"
      trust <- o .:? "AssumeRolePolicyDocument" .!= ""
      inline <- o .:? "PermissionPolicies" .!= [] >>= mapM (withObject "policy" (\p -> (,) <$> p .: "PolicyName" <*> (stored <$> p .: "PolicyValue")))
      session <- o .:? "MaxSessionDuration" .!= 3600
      pure (parseName name, RoleFound (stored trust) session (M.fromList inline))
    -- A list of ARNs, alone or under its name.
    arnsOf :: Value -> IO [Text]
    arnsOf found = case found of
      Object o | Just listed <- KM.lookup "AttachedPolicies" o -> arnsOf listed
      Array listed -> pure [arn | String arn <- toList listed]
      _ -> fail "not a list of policies"
    quota o key = o .:? key >>= maybe (pure (Quota False (-1) (-1))) (withObject "quota" (\q -> Quota <$> q .:? "enabled" .!= False <*> q .:? "max_size" .!= (-1) <*> q .:? "max_objects" .!= (-1)))

text :: Name -> String
text = nameString

-- The commands of a step. A step that the cluster refuses fails.
execute :: Declared -> Secrets -> Observed -> Step -> IO ()
execute declared secrets observed step = case step of
  Create (AuthEntity entity) -> grant entity True
  Update (AuthEntity entity) -> grant entity False
  Retire (AuthEntity entity) -> tell declared ["auth", "rm", text (managedName entity)]
  Create (Option section option) -> set section option
  Update (Option section option) -> set section option
  Retire (Option section option) -> tell declared ["config", "rm", text section, text option]
  Create (Module name) -> tell declared ["mgr", "module", "enable", text name]
  Update (Module _) -> pure ()
  Retire (Module name) -> tell declared ["mgr", "module", "disable", text name]
  Create (Slot slot) -> forM_ (M.lookup slot (osds declared)) $ \wanted -> tell declared ["osd", "new", T.unpack (osdUuid wanted), text slot]
  Update (Slot slot) -> forM_ (M.lookup slot (osds declared)) $ \wanted ->
    if M.lookup slot (slots observed) /= Just (osdUuid wanted)
      then fail ("osd." ++ text slot ++ " has another UUID in the cluster than declared: left as it is")
      else do
        -- Out when it is declared out and is in; in when it is up and out.
        case (osdOut wanted, M.lookup slot (slotStates observed)) of
          (True, Just (True, _)) -> tell declared ["osd", "out", text slot]
          (False, Just (False, True)) -> tell declared ["osd", "in", text slot]
          _ -> pure ()
        -- An OSD keeps its class until it is taken away.
        forM_ ((,) <$> osdClass wanted <*> M.lookup slot (slotClasses observed)) $ \(class', found) -> when (class' /= found) $ do
          unless (T.null found) $ tell declared ["osd", "crush", "rm-device-class", "osd." ++ text slot]
          tell declared ["osd", "crush", "set-device-class", T.unpack class', "osd." ++ text slot]
  Create (CrushRuleOf name) -> forM_ (M.lookup name (crushRules declared)) $ \rule' -> case rule' of
    CrushRule {} -> tell declared (["osd", "crush", "rule", "create-replicated", text name, text (root rule'), text (failureDomain rule')] ++ maybe [] (pure . text) (deviceClass rule'))
    ProfileRule profile' -> tell declared ["osd", "crush", "rule", "create-erasure", text name, text profile']
    -- A rule of its own steps is written into the CRUSH map, which Ceph's
    -- program reads and writes as text: with the number after the last rule's.
    StepsRule kind' steps -> do
      let at suffix = takeDirectory (status declared) </> ("crush." ++ suffix)
      held <- ask declared ["osd", "crush", "rule", "dump"] >>= parsed "osd crush rule dump" (withArray "rules" (mapM (withObject "rule" (.: "rule_id")) . toList))
      let number = 1 + maximum (0 : held) :: Integer
          written = T.unlines (["", "rule " <> nameText name <> " {", "\tid " <> T.pack (show number), "\ttype " <> kind'] ++ ["\tstep " <> step' | step' <- steps] ++ ["}"])
      ( do
          -- Ceph tells the map's version, and takes the new map only in place
          -- of that one: an OSD that joined the tree meanwhile stays in it.
          (got, _, told) <- command "ceph" (arguments declared ++ ["osd", "getcrushmap", "-o", at "bin"])
          unless (got == ExitSuccess) $ fail ("osd getcrushmap: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient told)))
          let version = [T.unpack word' | word' <- take 1 (reverse (T.words (TE.decodeUtf8Lenient told))), not (T.null word'), T.all (`elem` ['0' .. '9']) word']
          perform "crushtool" ["-d", at "bin", "-o", at "txt"]
          -- The map has its rules before its weight sets, if it has any.
          original <- BS.readFile (at "txt")
          let (before, weightSets) = BS.breakSubstring "\nchoose_args " original
          BS.writeFile (at "txt") (before <> TE.encodeUtf8 written <> weightSets)
          -- crushtool tells what it does not take of the rule.
          (compiled, told', refused) <- command "crushtool" ["-c", at "txt", "-o", at "new"]
          unless (compiled == ExitSuccess) $
            fail ("The CRUSH map does not take the steps of the rule " ++ text name ++ ": " ++ T.unpack (T.strip (TE.decodeUtf8Lenient (told' <> refused))))
          tell declared (["osd", "setcrushmap"] ++ version ++ ["-i", at "new"])
        )
        `finally` mapM_ (removeIfExists . at) ["bin", "txt", "new"]
  Update (CrushRuleOf _) -> pure ()
  Create (ProfileOf name) -> forM_ (M.lookup name (profiles declared)) $ \set' ->
    tell declared (["osd", "erasure-code-profile", "set", text name] ++ [text k ++ "=" ++ T.unpack v | (k, v) <- M.toList set'])
  -- Pools may use it: Ceph changes none in place.
  Update (ProfileOf name) -> fail ("The erasure code profile " ++ text name ++ " differs in the cluster from the declared one: left as it is")
  Create (OsdRelease release) -> tell declared ["osd", "require-osd-release", text release]
  Update (OsdRelease release) -> tell declared ["osd", "require-osd-release", text release]
  Create (GroupOf fs group) -> tellAdmin declared ["fs", "subvolumegroup", "create", text fs, text group]
  Update (GroupOf _ _) -> pure ()
  Create (SubvolumeOf fs group name) -> forM_ (declaredSubvolume fs group name) $ \subvolume ->
    tellAdmin declared (["fs", "subvolume", "create", text fs, text name] ++ grouped group ++ ["--size=" ++ show bytes | Just bytes <- [subvolumeSize subvolume], bytes > 0] ++ ["--namespace-isolated" | isolated subvolume])
  -- Never below what it holds; 0 is no bound, which Ceph calls inf.
  Update (SubvolumeOf fs group name) -> forM_ (declaredSubvolume fs group name >>= subvolumeSize) $ \bytes ->
    tellAdmin declared (["fs", "subvolume", "resize", text fs, text name, if bytes == 0 then "inf" else show bytes] ++ grouped group ++ ["--no_shrink"])
  Create (PoolOf name) -> forM_ (M.lookup name (pools declared)) $ \pool -> do
    -- With its rule, so that it never takes data by another one: a
    -- replicated pool waits for a declared rule that is not there yet, and
    -- a rule of this pass is there by now. An erasure-coded pool's rule is
    -- made by Ceph with the pool, unless one of that name is there.
    listed <- ask declared ["osd", "crush", "rule", "ls"] :: IO [Text]
    let named = [rule' | (property, rule') <- M.toList (properties pool), nameText property == "crush_rule"]
        given = map T.unpack (take 1 (filter (`elem` listed) named))
    -- An erasure-coded pool waits too, unless the rule is the one that Ceph
    -- itself makes with the pool: of the pool's name, or `erasure-code` for
    -- the default profile.
    let implicit = if maybe True ((== "default") . nameText) (profile pool) then "erasure-code" else nameText name
    when (not (null named) && null given && (poolType pool == Replicated || named /= [implicit])) $
      fail ("The CRUSH rule " ++ unwords (map T.unpack named) ++ " of the pool " ++ text name ++ " is not there yet")
    tell declared (["osd", "pool", "create", text name] ++ kind pool (not (null given)) ++ given)
    found <- ask declared ["osd", "pool", "ls", "detail"] >>= parsed "osd pool ls" (withArray "pools" (pure . toList))
    let this = [o | Object o <- found, KM.lookup "pool_name" o == Just (String (nameText name))]
    forM_ (take 1 this) (adjust name pool)
  Update (PoolOf name) -> forM_ ((,) <$> M.lookup name (pools declared) <*> M.lookup name (poolsFound observed)) (uncurry (adjust name))
  AdjustExistingPool name ->
    forM_ ((,) <$> M.lookup name (existingPoolProperties declared) <*> M.lookup name (existingPoolsFound observed)) $ \(wanted', found) ->
      adjustProperties (T.unpack (poolNameText name)) wanted' found >>= reportProperties
  Create (FilesystemOf name) -> forM_ (M.lookup name (filesystems declared)) $ \fs -> case dataPools fs of
    [] -> fail ("The filesystem " ++ text name ++ " needs a data pool")
    first : _ -> do
      tell declared ["fs", "new", text name, text (metadataPool fs), text first]
      open name fs (Mounted True False [first] KM.empty False Nothing)
  Update (FilesystemOf name) -> forM_ ((,) <$> M.lookup name (filesystems declared) <*> M.lookup name (filesystemsFound observed)) (uncurry (open name))
  -- No metadata server serves it, and no client reaches it.
  Shut (FilesystemOf name) -> do
    tell declared ["fs", "set", text name, "refuse_client_session", "true"]
    tell declared ["fs", "set", text name, "down", "true"]
  Create (NamespaceOf pool namespace) -> tellRbd declared ["namespace", "create", text pool ++ "/" ++ text namespace]
  Update (NamespaceOf _ _) -> pure ()
  Create (ImageOf pool namespace name) -> forM_ (declaredImage pool namespace name) $ \wanted' -> case imageParent wanted' of
    Nothing -> tellRbd declared (["create", "--size", show (size wanted') ++ "B", imageSpec pool namespace name] ++ concat [["--image-feature", text feature] | feature <- features wanted'])
    -- A clone, of a snapshot that is protected: clones depend on it.
    Just from -> do
      let source = imageSpec (parentPool from) (parentNamespace from) (parentImage from)
      told <- askRbd declared ["snap", "ls", source] >>= parsed "rbd snap ls" (withArray "snapshots" (mapM (withObject "snapshot" (\o -> (,) <$> o .: "name" <*> o .:? "protected" .!= Bool False)) . toList))
      case lookup (nameText (parentSnapshot from)) told of
        Nothing -> fail ("The snapshot " ++ source ++ "@" ++ text (parentSnapshot from) ++ " is not there yet")
        Just guarded -> unless (guarded `elem` [Bool True, String "true"]) $ tellRbd declared ["snap", "protect", source ++ "@" ++ text (parentSnapshot from)]
      tellRbd declared (["clone", source ++ "@" ++ text (parentSnapshot from), imageSpec pool namespace name] ++ concat [["--image-feature", text feature] | feature <- features wanted'])
  Create (PoolMirrorOf pool) -> forM_ (M.lookup pool (rbd declared) >>= poolMirroring) $ \wanted' -> tellRbd declared ["mirror", "pool", "enable", text pool, T.unpack (mirrorMode wanted')]
  Update (PoolMirrorOf pool) -> forM_ (M.lookup pool (rbd declared) >>= poolMirroring) $ \wanted' -> tellRbd declared ["mirror", "pool", "enable", text pool, T.unpack (mirrorMode wanted')]
  Create (PoolPeerOf pool site) -> forM_ (poolPeer pool site) $ \peer ->
    tellRbd declared ["mirror", "pool", "peer", "add", text pool, T.unpack (peerClient peer) ++ "@" ++ text site, "--direction", T.unpack (peerDirection peer)]
  Update (PoolPeerOf pool site) -> forM_ ((,) <$> poolPeer pool site <*> (M.lookup pool (poolMirrorsFound observed) >>= M.lookup site . snd)) $ \(peer, (uuid, _, _)) -> do
    tellRbd declared ["mirror", "pool", "peer", "set", text pool, T.unpack uuid, "client", T.unpack (peerClient peer)]
    tellRbd declared ["mirror", "pool", "peer", "set", text pool, T.unpack uuid, "direction", T.unpack (peerDirection peer)]
  Retire (PoolPeerOf pool site) -> forM_ (M.lookup pool (poolMirrorsFound observed) >>= M.lookup site . snd) $ \(uuid, _, _) ->
    tellRbd declared ["mirror", "pool", "peer", "remove", text pool, T.unpack uuid]
  Create (ImageMirrorOf pool namespace name) -> forM_ (declaredImage pool namespace name >>= imageMirroring) $ \mode ->
    tellRbd declared ["mirror", "image", "enable", imageSpec pool namespace name, T.unpack mode]
  -- Only by turning it off, which has the other cluster remove its copy.
  Update (ImageMirrorOf pool namespace name) -> fail ("The RBD image " ++ imageSpec pool namespace name ++ " mirrors in another mode than declared: left as it is")
  Create (FsMirrorOf fs) -> tellAdmin declared ["fs", "snapshot", "mirror", "enable", text fs]
  Update (FsMirrorOf _) -> pure ()
  Create (FsPeerOf fs site) -> forM_ (fsPeer fs site) $ \peer ->
    tellAdmin declared ["fs", "snapshot", "mirror", "peer_add", text fs, T.unpack (fsPeerClient peer) ++ "@" ++ text site, text (fsPeerFs peer)]
  -- The managers change no peer: it is added anew.
  Update (FsPeerOf fs site) -> forM_ ((,) <$> fsPeer fs site <*> (M.lookup fs (fsMirrorsFound observed) >>= M.lookup site)) $ \(peer, (uuid, _, _)) -> do
    tellAdmin declared ["fs", "snapshot", "mirror", "peer_remove", text fs, T.unpack uuid]
    tellAdmin declared ["fs", "snapshot", "mirror", "peer_add", text fs, T.unpack (fsPeerClient peer) ++ "@" ++ text site, text (fsPeerFs peer)]
  Retire (FsPeerOf fs site) -> forM_ (M.lookup fs (fsMirrorsFound observed) >>= M.lookup site) $ \(uuid, _, _) ->
    tellAdmin declared ["fs", "snapshot", "mirror", "peer_remove", text fs, T.unpack uuid]
  Create (SnapshotOf pool namespace name snapshot) -> do
    tellRbd declared ["snap", "create", imageSpec pool namespace name ++ "@" ++ text snapshot]
    when (guards pool namespace name snapshot) $ tellRbd declared ["snap", "protect", imageSpec pool namespace name ++ "@" ++ text snapshot]
  Update (SnapshotOf pool namespace name snapshot) -> tellRbd declared ["snap", "protect", imageSpec pool namespace name ++ "@" ++ text snapshot]
  -- An image only grows: a smaller one would lose data.
  Update (ImageOf pool namespace name) -> forM_ ((,) <$> declaredImage pool namespace name <*> M.lookup (pool, namespace, name) (imagesFound observed)) $ \(image, bytes) ->
    if size image > bytes
      then tellRbd declared ["resize", "--size", show (size image) ++ "B", imageSpec pool namespace name]
      else fail ("The RBD image " ++ imageSpec pool namespace name ++ " is larger in the cluster than declared: left as it is")
  Create (Entry roster' entry) -> roll roster' True entry
  -- A schedule that the manager stopped, as when its directory was not
  -- there, is in force again.
  Update (Entry (SnapSchedules fs path) entry) -> tellAdmin declared (["fs", "snap-schedule", "activate", T.unpack path] ++ map T.unpack (T.words entry) ++ ["--fs", text fs])
  Update (Entry _ _) -> pure ()
  Retire (Entry roster' entry) -> roll roster' False entry
  Create (BucketOf name) -> forM_ (M.lookup name (rgwBuckets declared)) $ \bucket -> do
    s3 name bucket "PUT" "" Nothing
    shapeBucket name bucket
  Update (BucketOf name) -> forM_ (M.lookup name (rgwBuckets declared)) (shapeBucket name)
  Create (AccountOf held) -> enroll "create" held
  Update (AccountOf held) -> enroll "modify" held
  Create (RoleOf held name) -> forM_ (declaredRole held name) $ \role -> do
    tellGateway declared (["role", "create", "--role-name", text name, "--path", T.unpack (rolePath role), "--assume-role-policy-doc", document (roleTrust role)] ++ within held)
    shape held name
  Update (RoleOf held name) -> forM_ (declaredRole held name) $ \role -> do
    tellGateway declared (["role-trust-policy", "modify", "--role-name", text name, "--assume-role-policy-doc", document (roleTrust role)] ++ within held)
    shape held name
  Retire (RoleOf held name) -> tellGateway declared (["role", "delete", "--role-name", text name] ++ within held)
  -- The dashboard makes a user with a password, and takes the declared
  -- hash of one afterwards: the user starts with a password that nobody
  -- knows.
  Create (BoardUser user) -> do
    noise <- withBinaryFile "/dev/urandom" ReadMode (`BS.hGet` 32)
    secretly (TE.encodeUtf8 (T.pack (show (hashWith SHA256 noise)))) $ \path ->
      tellAdmin declared ["dashboard", "ac-user-create", text user, "-i", path, "--force-password"]
    account user
  Update (BoardUser user) -> account user
  Retire (BoardUser user) -> tellAdmin declared ["dashboard", "ac-user-delete", text user]
  Create BoardCert -> certify
  Update BoardCert -> certify
  Create (SiteOf _) -> establish
  Update (SiteOf _) -> establish
  Create (GatewayUser uid) -> forM_ (M.lookup uid (rgwUsers declared)) $ \user -> do
    tellGateway declared (["user", "create", "--uid", text uid] ++ account' user)
    limits uid user
    setKeys uid (wantedKeys secrets uid)
  Update (GatewayUser uid) -> forM_ ((,) <$> M.lookup uid (rgwUsers declared) <*> M.lookup uid (gatewayUsers observed)) $ \(user, found) -> do
    -- The gateway moves no user out of its account: one that is in
    -- another than declared keeps it, with its declared keys.
    let moved = maybe False (\wanted' -> not (T.null (accountOf found)) && wanted' /= accountOf found) (userAccount user)
    tellGateway declared (["user", "modify", "--uid", text uid] ++ (if moved then account' user {userAccount = Nothing} else account' user))
    limits uid user
    -- Its keys first: a user that was suspended may still have old ones.
    setKeys uid (wantedKeys secrets uid)
    when (suspended found) $ tellGateway declared ["user", "enable", "--uid", text uid]
    when moved $ fail ("The gateway user " ++ text uid ++ " is of the account " ++ T.unpack (accountOf found) ++ ", which the gateway moves no user out of")
  -- The user keeps its buckets and objects, and no key opens them.
  Shut (GatewayUser uid) -> do
    tellGateway declared ["user", "suspend", "--uid", text uid]
    setKeys uid M.empty
  Leave name -> tell declared ["mon", "rm", text name]
  Expel raw
    | "-" `T.isPrefixOf` raw -> fail ("The entity " ++ T.unpack raw ++ " cannot be named to Ceph's command: remove it by hand")
    | otherwise -> tell declared ["auth", "rm", T.unpack raw]
  where
    -- The command that adds an entry to a list, or removes it.
    -- Adds an entry to a list, or removes it.
    roll roster' adds entry = case roster' of
      SnapSchedules fs path -> tellAdmin declared (["fs", "snap-schedule", change, T.unpack path] ++ map T.unpack (T.words entry) ++ ["--fs", text fs])
      SnapRetention fs path -> tellAdmin declared ["fs", "snap-schedule", "retention", change, T.unpack path, T.unpack entry, "--fs", text fs]
      TrashPurge spec -> tellAdmin declared (["rbd", "trash", "purge", "schedule", change, T.unpack spec] ++ map T.unpack (T.words entry))
      MirrorSchedules spec -> tellAdmin declared (["rbd", "mirror", "snapshot", "schedule", change, T.unpack spec] ++ map T.unpack (T.words entry))
      MirrorDirectories fs -> tellAdmin declared ["fs", "snapshot", "mirror", if adds then "add" else "remove", text fs, T.unpack entry]
      UserPolicies uid -> tellGateway declared ["user", "policy", turn, "--uid", text uid, "--policy-arn", T.unpack entry]
      where
        change = if adds then "add" else "remove"
        turn = if adds then "attach" else "detach"
    -- A bucket's declared versioning, and its policy, or none.
    shapeBucket name bucket = do
      forM_ (bucketVersioning bucket) $ \on ->
        s3 name bucket "PUT" "?versioning=" (Just ("<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>" <> (if on then "Enabled" else "Suspended") <> "</Status></VersioningConfiguration>"))
      case bucketPolicy bucket of
        Just policy -> s3 name bucket "PUT" "?policy=" (Just (TE.encodeUtf8 (policyText policy)))
        Nothing -> when (maybe False (isJust . snd) (M.lookup name (bucketsFound observed))) $ s3 name bucket "DELETE" "?policy=" Nothing
    -- A request to the gateway's S3 as the bucket's user, with its first
    -- key. The key reaches curl on its input, never as an argument.
    s3 name bucket verb query body = do
      endpoint <- maybe (fail "No gateway is declared to make the buckets through") pure (rgwEndpoint declared)
      (access, secret) <- maybe (fail ("The user " ++ text (bucketOwner bucket) ++ " has no key to make its bucket " ++ text name ++ " with")) pure (listToMaybe (M.toList (wantedKeys secrets (bucketOwner bucket))))
      let url = T.unpack (T.dropWhileEnd (== '/') endpoint) ++ "/" ++ text name ++ query
          config = TE.encodeUtf8 ("user = \"" <> access <> ":" <> secret <> "\"\n")
          request extra = do
            (status, shown, errors) <-
              timeout 600000000 (filterBytes "curl" (["--silent", "--show-error", "--fail-with-body", "--max-time", "60", "--noproxy", "*", "--aws-sigv4", "aws:amz:default:s3", "--config", "-", "--request", verb] ++ extra ++ [url]) config)
                >>= maybe (fail ("S3 " ++ verb ++ " " ++ url ++ " did not end in time")) pure
            unless (status == ExitSuccess) $
              fail ("S3 " ++ verb ++ " " ++ url ++ ": " ++ T.unpack (T.strip (TE.decodeUtf8Lenient (shown <> errors))))
      -- A body as an upload, which the gateway takes signed as curl signs it.
      maybe (request []) (\contents -> secretly contents (\path -> request ["--upload-file", path])) body
    within = maybe [] (\held -> ["--account-id", T.unpack held])
    enroll verb held = forM_ (M.lookup held (rgwAccounts declared)) $ \wanted' ->
      tellGateway declared $
        ["account", verb, "--account-id", T.unpack held, "--account-name", T.unpack (accountTitle wanted')]
          ++ maybe [] (\mail -> ["--email", T.unpack mail]) (accountMail wanted')
          ++ concat [["--" ++ T.unpack (T.replace "_" "-" bound), show count] | (bound, count) <- M.toList (accountLimits wanted')]
    document = T.unpack . TE.decodeUtf8Lenient . BL.toStrict . encode
    declaredRole held name = listToMaybe [role | role <- rgwRoles declared, roleAccount role == held, roleName role == name]
    -- What a role has beside who may take it: its session's length, and
    -- its own policies, which are exactly the declared ones.
    shape held name = forM_ (declaredRole held name) $ \role -> do
      forM_ (roleSession role) $ \seconds -> tellGateway declared (["role", "update", "--role-name", text name, "--max-session-duration", show seconds] ++ within held)
      forM_ (M.toList (roleInline role)) $ \(policy, allowed) ->
        tellGateway declared (["role-policy", "put", "--role-name", text name, "--policy-name", T.unpack policy, "--policy-doc", document allowed] ++ within held)
      forM_ (maybe [] (M.keys . foundInline) (M.lookup (held, name) (rolesFound observed))) $ \policy ->
        unless (M.member policy (roleInline role)) $ tellGateway declared (["role-policy", "delete", "--role-name", text name, "--policy-name", T.unpack policy] ++ within held)
    -- A file that only this program reads, for what a command takes from one.
    secretly :: BS.ByteString -> (FilePath -> IO ()) -> IO ()
    secretly contents action = do
      let path = takeDirectory (status declared) </> "input"
      file <- privateFile path
      write Atomic (Just 0o600) file contents
      action path `finally` removeIfExists path
    account user = forM_ (dashboard declared >>= M.lookup user . dashboardUsers) $ \wanted' -> do
      hash <- maybe (fail ("No password hash for the dashboard's user " ++ text user)) pure (M.lookup user (dashboardHashes secrets))
      secretly (TE.encodeUtf8 hash) $ \path -> tellAdmin declared ["dashboard", "ac-user-set-password-hash", text user, "-i", path]
      tellAdmin declared (["dashboard", "ac-user-set-roles", text user] ++ map text (userRoles wanted'))
      when (isJust (userName wanted') || isJust (userEmail wanted')) $
        tellAdmin declared ["dashboard", "ac-user-set-info", text user, maybe "" T.unpack (userName wanted'), maybe "" T.unpack (userEmail wanted')]
      tellAdmin declared ["dashboard", if userEnabled wanted' then "ac-user-enable" else "ac-user-disable", text user]
    -- The dashboard reads its certificate when it starts: the managers
    -- start it anew.
    certify = forM_ (dashboard declared) $ \board -> do
      forM_ (dashboardCert board) $ \path -> tellAdmin declared ["dashboard", "set-ssl-certificate", "-i", path]
      forM_ (dashboardKey board) $ \path -> tellAdmin declared ["dashboard", "set-ssl-certificate-key", "-i", path]
      tell declared ["mgr", "module", "disable", "dashboard"]
      tell declared ["mgr", "module", "enable", "dashboard"]
    account' user =
      ["--display-name", T.unpack (displayName user)]
        ++ maybe [] (\e -> ["--email", T.unpack e]) (email user)
        ++ maybe [] (\n -> ["--max-buckets", show n]) (maxBuckets user)
        ++ maybe [] (\held -> ["--account-id", T.unpack held, "--account-root=" ++ (if userRoot user then "1" else "0")]) (userAccount user)
        ++ ["--system=" ++ (if userSystem user then "1" else "0")]
    -- The realm, its zone group and its zone, under their declared names:
    -- the gateway's own `default` ones, which it makes when it first runs,
    -- take the names, and keep their pools. Then what the declaration sets
    -- in them, and the realm's period, which the gateways follow.
    -- A zone that is not the realm's master pulls the realm from the master,
    -- and joins the zone group that it names: the master keeps the zone
    -- group. The zone's system key lets it reach the master.
    establish = forM_ ((,) <$> rgwSite declared <*> siteFound observed) $ \(site, found) -> do
      let realm' = text (siteRealm site)
          group = text (zonegroup site)
          zone' = text (zone site)
          fresh = nameText (siteRealm site) `notElem` realmsFound found
          hasGroup = isJust (zonegroupNow found)
          hasZone = isJust (zoneNow found)
          secondary = isJust (siteMaster site)
      -- A zone group or zone of another realm is not moved to this one: not
      -- those of the declared names, as a realm's name that was mistyped
      -- would have it, and not the `default` ones that would take the names.
      own <-
        if fresh
          then pure Nothing
          else askGateway declared ["realm", "get", "--rgw-realm", realm'] >>= parsed "realm get" (withObject "realm" (\o -> o .:? "id")) :: IO (Maybe Text)
      let foreign' (Object o) = case KM.lookup "realm_id" o of
            Just (String held) -> not (T.null held) && Just held /= own
            _ -> False
          foreign' _ = False
      renamed <-
        sequence $
          [askGateway declared ["zonegroup", "get", "--rgw-zonegroup", "default"] :: IO Value | not secondary, not hasGroup, "default" `elem` zonegroupsFound found]
            ++ [askGateway declared ["zone", "get", "--rgw-zone", "default"] :: IO Value | not hasZone, "default" `elem` zonesFound found]
      when (any foreign' (renamed ++ [v | Just v <- [zonegroupNow found, zoneNow found]])) $
        fail ("A zone group or zone that the declaration names, or would name, is of another realm than " ++ realm' ++ ": left as they are")
      -- Before anything is made: a cluster with zone groups or zones under
      -- other names is left as it is.
      when (not secondary && not hasGroup && not (null (zonegroupsFound found)) && "default" `notElem` zonegroupsFound found) $
        fail ("The cluster has zone groups, and none named " ++ group ++ " or default: left as they are")
      when (not hasZone && not (null (zonesFound found)) && "default" `notElem` zonesFound found) $
        fail ("The cluster has zones, and none named " ++ zone' ++ " or default: left as they are")
      case siteMaster site of
        Nothing -> do
          when fresh $ tellGateway declared ["realm", "create", "--rgw-realm", realm', "--default"]
          unless hasGroup $ case zonegroupsFound found of
            groups
              | "default" `elem` groups -> tellGateway declared ["zonegroup", "rename", "--rgw-zonegroup", "default", "--zonegroup-new-name", group]
              | null groups -> tellGateway declared ["zonegroup", "create", "--rgw-zonegroup", group, "--rgw-realm", realm', "--master", "--default"]
              | otherwise -> fail ("The cluster has zone groups, and none named " ++ group ++ " or default: left as they are")
          unless hasZone $ case zonesFound found of
            zones
              | "default" `elem` zones -> tellGateway declared ["zone", "rename", "--rgw-zone", "default", "--zone-new-name", zone', "--rgw-zonegroup", group]
              | null zones -> tellGateway declared ["zone", "create", "--rgw-zonegroup", group, "--rgw-zone", zone', "--master", "--default"]
              | otherwise -> fail ("The cluster has zones, and none named " ++ zone' ++ " or default: left as they are")
          -- When they were made or named now, or when an earlier run got only
          -- part of the way and one of them is of no realm yet: the zone group
          -- and zone are the realm's, its master ones, and the default. Not
          -- otherwise: a zone that follows another cluster's master stays what
          -- it is.
          when (fresh || not hasGroup || not hasZone || unplaced (zonegroupNow found) || unplaced (zoneNow found)) $ do
            tellGateway declared ["zonegroup", "modify", "--rgw-realm", realm', "--rgw-zonegroup", group, "--master", "--default"]
            tellGateway declared ["zone", "modify", "--rgw-realm", realm', "--rgw-zonegroup", group, "--rgw-zone", zone', "--master", "--default"]
        Just url -> do
          when fresh $ pullRealm site url
          unless hasZone $ case zonesFound found of
            zones
              | "default" `elem` zones -> do
                  tellGateway declared ["zone", "rename", "--rgw-zone", "default", "--zone-new-name", zone']
                  tellGateway declared ["zonegroup", "add", "--rgw-realm", realm', "--rgw-zonegroup", group, "--rgw-zone", zone']
              | null zones -> tellGateway declared ["zone", "create", "--rgw-realm", realm', "--rgw-zonegroup", group, "--rgw-zone", zone', "--default"]
              | otherwise -> fail ("The cluster has zones, and none named " ++ zone' ++ " or default: left as they are")
          when (fresh || not hasZone || unplaced (zoneNow found)) $
            tellGateway declared ["zone", "modify", "--rgw-realm", realm', "--rgw-zonegroup", group, "--rgw-zone", zone', "--default"]
      -- Where the zone serves, for the other zones; the master's zone group
      -- serves there too.
      groupBefore <- askGateway declared ["zonegroup", "get", "--rgw-zonegroup", group] :: IO Value
      unless (null (zoneEndpoints site)) $ do
        when (zoneEndpointsIn site groupBefore /= Just (zoneEndpoints site)) $
          tellGateway declared ["zone", "modify", "--rgw-zonegroup", group, "--rgw-zone", zone', "--endpoints", T.unpack (T.intercalate "," (zoneEndpoints site))]
        when (not secondary && groupEndpoints groupBefore /= zoneEndpoints site) $
          tellGateway declared ["zonegroup", "modify", "--rgw-zonegroup", group, "--endpoints", T.unpack (T.intercalate "," (zoneEndpoints site))]
      groupNow <- askGateway declared ["zonegroup", "get", "--rgw-zonegroup", group] :: IO Value
      let groupWanted = merged (zonegroupSettings site) groupNow
      when (groupWanted /= groupNow) $ feedGateway ["zonegroup", "set", "--rgw-zonegroup", group] groupWanted
      -- The zone's system key reaches the gateway on its input, with the zone.
      zoneNow' <- askGateway declared ["zone", "get", "--rgw-zone", zone'] :: IO Value
      let zoneWanted = keyed site secrets (merged (zoneSettings site) zoneNow')
      when (zoneWanted /= zoneNow') $ feedGateway ["zone", "set", "--rgw-zone", zone'] zoneWanted
      -- What the gateway did not take as it was set, as a field that it does
      -- not know or a list that it orders otherwise, would be set again with
      -- every pass: the period is not taken, and the step fails instead.
      groupSet <- askGateway declared ["zonegroup", "get", "--rgw-zonegroup", group] :: IO Value
      when (merged (zonegroupSettings site) groupSet /= groupSet) $
        fail ("The zone group " ++ group ++ " does not keep what the declaration sets in it: write it as `radosgw-admin zonegroup get` prints it")
      zoneSet <- askGateway declared ["zone", "get", "--rgw-zone", zone'] :: IO Value
      when (keyed site secrets (merged (zoneSettings site) zoneSet) /= zoneSet) $
        fail ("The zone " ++ zone' ++ " does not keep what the declaration sets in it: write it as `radosgw-admin zone get` prints it")
      -- A zone that is not the master's gives the period to the master,
      -- through the master's endpoints, as its system key.
      tellGateway declared ["period", "update", "--commit", "--rgw-realm", realm']
      groupThen <- askGateway declared ["zonegroup", "get", "--rgw-zonegroup", group] :: IO Value
      zoneThen <- askGateway declared ["zone", "get", "--rgw-zone", zone'] :: IO Value
      tell declared ["config-key", "set", T.unpack siteNote, T.unpack (siteStamp site groupThen zoneThen)]
    -- The realm from its master zone, as the zone's system key. The key
    -- reaches radosgw-admin in its environment, which other users of the
    -- machine cannot read, as they could its arguments.
    pullRealm site url = case (systemAccess site, systemSecret secrets) of
      (Just access, Just secret) -> do
        environment <- getEnvironment
        let keys = "--access-key " ++ T.unpack access ++ " --secret " ++ T.unpack (secretKeyText secret)
            spec =
              (proc "radosgw-admin" (administrator declared ++ ["realm", "pull", "--url", T.unpack url, "--rgw-realm", text (siteRealm site), "--default"]))
                { env = Just (("CEPH_ARGS", keys) : filter ((/= "CEPH_ARGS") . fst) environment),
                  close_fds = True
                }
        (status, _, errors) <- timeout 600000000 (readCreateProcessWithExitCode spec "") >>= maybe (fail "radosgw-admin realm pull did not end in time") pure
        unless (status == ExitSuccess) $ fail ("radosgw-admin realm pull " ++ T.unpack url ++ " failed: " ++ errors)
      _ -> fail ("The zone " ++ text (zone site) ++ " pulls its realm with its system key, which the declaration does not have")
    -- Of no realm, as the gateway's own zone group and zone are.
    unplaced (Just (Object o)) = KM.lookup "realm_id" o `elem` [Nothing, Just (String "")]
    unplaced _ = False
    -- What a command of the gateway's administration reads on its input.
    feedGateway words' value = do
      (status, _, errors) <-
        timeout 600000000 (filterBytes "radosgw-admin" (administrator declared ++ words') (BL.toStrict (encode value)))
          >>= maybe (fail ("radosgw-admin " ++ unwords (take 2 words') ++ " did not end in time")) pure
      unless (status == ExitSuccess) $
        fail ("radosgw-admin " ++ unwords (take 2 words') ++ " failed: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient errors)))
    -- The user's keys become exactly these. They reach the gateway in the
    -- user's metadata on standard input, never as arguments, which other
    -- users of the machine could read.
    setKeys :: Name -> M.Map Text Text -> IO ()
    setKeys uid keys = do
      metadata <- askGateway declared ["metadata", "get", "user:" ++ text uid] :: IO Value
      let listed = [object ["user" .= nameText uid, "access_key" .= access, "secret_key" .= secret] | (access, secret) <- M.toList keys]
          updated = case metadata of
            Object whole | Just (Object inner) <- KM.lookup "data" whole -> Object (KM.insert "data" (Object (KM.insert "keys" (toJSON listed) inner)) whole)
            other -> other
      (status, _, errors) <-
        timeout 600000000 (filterBytes "radosgw-admin" (administrator declared ++ ["metadata", "put", "user:" ++ text uid]) (BL.toStrict (encode updated)))
          >>= maybe (fail ("radosgw-admin metadata put user:" ++ text uid ++ " did not end in time")) pure
      unless (status == ExitSuccess) $
        fail ("radosgw-admin metadata put user:" ++ text uid ++ " failed: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient errors)))
    grouped = maybe [] (\group -> ["--group_name", text group])
    declaredSubvolume fs group name = M.lookup fs (filesystems declared) >>= \found -> listToMaybe [s | s <- subvolumes found, subvolumeGroup s == group, subvolumeName s == name]
    -- A declared quota is set and enforced; one that is not declared is left.
    -- -1 is no bound. The gateway rounds bytes down to KiB before it takes a
    -- negative number for -1: -1 byte would become 0.
    limits uid user = forM_ [("user", userQuota user), ("bucket", bucketQuota user)] $ \(scope, declared') -> forM_ declared' $ \quota -> do
      let size n = "--max-size=" ++ show (if n == -1 then -2048 else n)
      tellGateway declared (["quota", "set", "--quota-scope=" ++ scope, "--uid", text uid] ++ maybe [] (pure . size) (maxBytes quota) ++ maybe [] (\n -> ["--max-objects=" ++ show n]) (maxObjects quota))
      tellGateway declared ["quota", "enable", "--quota-scope=" ++ scope, "--uid", text uid]
    imageSpec pool namespace name = text pool ++ "/" ++ maybe "" ((++ "/") . text) namespace ++ text name
    poolPeer pool site = M.lookup pool (rbd declared) >>= poolMirroring >>= M.lookup site . mirrorPeers
    fsPeer fs site = M.lookup fs (filesystems declared) >>= fsMirroring >>= M.lookup site
    guards pool namespace name snapshot = or [snapshotProtected s | Just wanted' <- [declaredImage pool namespace name], s <- imageSnapshots wanted', snapshotName s == snapshot]
    declaredImage pool namespace name = M.lookup pool (rbd declared) >>= \found -> listToMaybe [i | i <- images found, imageNamespace i == namespace, imageName i == name]
    open name fs mounted = do
      -- Before anything changes: the filesystem is then left as it is.
      when (poolsMismatch fs mounted) $
        fail ("The filesystem " ++ text name ++ " has another metadata pool or default data pool in the cluster than declared: left as it is")
      when (refusing mounted && not (wantsRefusal fs)) $ tell declared ["fs", "set", text name, "refuse_client_session", "false"]
      unless (joinable mounted || wantsDown fs) $ tell declared ["fs", "set", text name, "down", "false"]
      forM_ (missingDataPools fs mounted) $ \pool -> tell declared ["fs", "add_data_pool", text name, text pool]
      forM_ (changedSettings fs mounted) $ \(setting, v) -> tell declared ["fs", "set", text name, text setting, T.unpack v]
    -- An option for a mask alone is declared under the mask, and set under
    -- `global` with it.
    set section option = do
      let under = [s | s <- section : maybe [] pure (T.stripPrefix "global/" (nameText section) >>= parseName), M.member s (config declared)]
      forM_ (take 1 under >>= \s -> maybe [] pure (M.lookup s (config declared) >>= M.lookup option)) $ \v ->
        tell declared ["config", "set", text section, text option, T.unpack v]
    -- The profile is named when a rule follows it.
    kind pool ruled = case (poolType pool, profile pool) of
      (Erasure, Just profile') -> ["erasure", text profile']
      (Erasure, Nothing) -> "erasure" : ["default" | ruled]
      (Replicated, _) -> ["replicated"]
    adjustProperties pool wanted' found = do
      -- What forbids changes is lifted first and set last; the size comes
      -- before what depends on it, and the least size is set again after
      -- it, since Ceph sets its own with a size.
      let changes = changedProperties (rules observed) wanted' found
          protection = ["nosizechange", "nopgchange", "nodelete"]
          turn (property, v)
            | nameText property `elem` protection = if v `elem` ["true", "1"] then 3 else 0 :: Int
            | nameText property == "size" = 1
            | otherwise = 2
          resized = any ((== "size") . nameText . fst) changes
          least = [(property, v) | (property, v) <- M.toList wanted', nameText property == "min_size", resized, property `notElem` map fst changes]
      -- A property that the cluster refuses does not keep the others from
      -- being set: one that depends on another, as a number of placement
      -- groups on its limit, is taken in the next pass.
      fmap concat . forM (sortOn turn (changes ++ least)) $ \(property, v) ->
        either (\failure -> [text property ++ ": " ++ describe failure]) (const [])
          <$> trySync (tell declared (["osd", "pool", "set", pool, text property, T.unpack v] ++ ["--yes-i-really-mean-it" | nameText property == "size", v == "1"]))
    adjust name pool found = do
      refused <- adjustProperties (text name) (properties pool) found
      forM_ (changedQuota pool found) $ \(bound, bytes) ->
        tell declared ["osd", "pool", "set-quota", text name, T.unpack bound, show bytes]
      forM_ (missingApplications pool found) $ \(app, metadata) -> do
        let have = case KM.lookup "application_metadata" found of
              Just (Object apps) -> KM.member (K.fromText (nameText app)) apps
              _ -> False
        unless have $ tell declared ["osd", "pool", "application", "enable", text name, text app, "--yes-i-really-mean-it"]
        forM_ metadata $ \(k, v) -> tell declared ["osd", "pool", "application", "set", text name, text app, text k, T.unpack v]
      -- Told at the end: the rest was set meanwhile.
      reportProperties refused
    reportProperties refused = unless (null refused) $ fail (unwords (map (++ ";") refused))
    -- The key reaches the cluster in a keyring that only this program
    -- reads. A new entity gets its capabilities with it. An entity whose key
    -- changes is imported, with its capabilities, so that it never is
    -- without them; one whose key stays only gets its capabilities set.
    grant entity new = forM_ (M.lookup (managedName entity) (granted secrets)) $ \g -> do
      let name = managedName entity
          sameKey = (fst <$> M.lookup name (entities observed)) == Just (keyText (key g))
          words' = concat [[text service, T.unpack cap] | (service, cap) <- M.toList (caps g)]
          path = takeDirectory (status declared) </> "import.keyring"
          quoted cap = "\"" <> T.replace "\"" "\\\"" (T.replace "\\" "\\\\" cap) <> "\""
          keyring' withCaps =
            T.unlines $
              ["[" <> nameText name <> "]", "\tkey = " <> keyText (key g)]
                ++ ["\tcaps " <> nameText service <> " = " <> quoted cap | withCaps, (service, cap) <- M.toList (caps g)]
          with contents action = do
            file <- privateFile path
            write Atomic (Just 0o600) file (TE.encodeUtf8 contents)
            action `finally` removeIfExists path
      if new
        then with (keyring' False) (tell declared (["auth", "add", text name] ++ words' ++ ["-i", path]))
        else do
          unless sameKey $ with (keyring' True) (tell declared ["auth", "import", "-i", path])
          unless (null words') $ tell declared (["auth", "caps", text name] ++ words')

-- The cluster's note of the declaration that it took last, with the monitors.
note :: String
note = "idr/declaration"

accepted :: Declared -> IO (Maybe Text)
accepted declared = M.lookup (T.pack note) <$> (ask declared ["config-key", "dump", note] :: IO (M.Map Text Text))

accept :: Declared -> Text -> IO ()
accept declared written = tell declared ["config-key", "set", note, T.unpack written]

-- The cluster's note of the zone group and zone that the realm's period took.
siteNote :: Text
siteNote = "idr/rgw-site"
