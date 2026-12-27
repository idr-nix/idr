{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE OverloadedStrings #-}

-- What to change in a cluster so that it is as declared. A step that removes
-- takes only a resource whose class lets it go: no step removes a pool or an
-- OSD, which hold data. The kernel decides each resource's step.
module IDR.Ceph.Apply.Plan
  ( Class (..),
    Resource (..),
    Step (..),
    Managed,
    managed,
    managedName,
    Observed (..),
    Mounted (..),
    Account (..),
    AccountFound (..),
    RoleFound (..),
    BoardAccount (..),
    SiteFound (..),
    merged,
    siteStamp,
    keyed,
    zoneEndpointsIn,
    groupEndpoints,
    wantedKeys,
    policyText,
    bucketSpec,
    missingDataPools,
    changedSettings,
    Part (..),
    plan,
    changedProperties,
    changedQuota,
    Quota (..),
    quotaDiffers,
    releaseOf,
    wantsRefusal,
    wantsDown,
    poolsMismatch,
    missingApplications,
    undeclared,
    poolDiffers,
    describeStep,
  )
where

import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson (Value (..), encode, toJSON)
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap (KeyMap)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Lazy qualified as BL
import Data.Char (isDigit)
import Data.Foldable (toList)
import Data.Kind (Type)
import Data.List (partition, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, listToMaybe)
import Data.Scientific (floatingOrInteger)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read (decimal, double)
import IDR.Ceph.Apply.Declared
import IDR.Ceph.Types
import MAlonzo.Code.IDR.Ceph.Foreign (decideClosable, decideKept, decideRemovable, leaves)

data Class = Removable | Closable | Kept

-- An entity that the declaration governs: any but the monitors' own, with
-- which the cluster is governed.
newtype Managed = Managed Name
  deriving (Eq, Ord)

managed :: Name -> Maybe Managed
managed name
  | nameText name == "mon." = Nothing
  | otherwise = Just (Managed name)

managedName :: Managed -> Name
managedName (Managed name) = name

data Resource (c :: Class) :: Type where
  AuthEntity :: Managed -> Resource 'Removable
  -- A section's option of the central configuration.
  Option :: Name -> Name -> Resource 'Removable
  Module :: Name -> Resource 'Removable
  PoolOf :: Name -> Resource 'Kept
  -- A replicated CRUSH rule, and an erasure code profile.
  CrushRuleOf :: Name -> Resource 'Kept
  ProfileOf :: Name -> Resource 'Kept
  -- The release that every OSD must run at least.
  OsdRelease :: Name -> Resource 'Kept
  -- A filesystem's subvolume group, and a subvolume in a group or in none.
  GroupOf :: Name -> Name -> Resource 'Kept
  SubvolumeOf :: Name -> Maybe Name -> Name -> Resource 'Kept
  -- An OSD's number in the cluster.
  Slot :: Name -> Resource 'Kept
  FilesystemOf :: Name -> Resource 'Closable
  -- A pool's RBD namespace.
  NamespaceOf :: Name -> Name -> Resource 'Kept
  -- A pool's RBD image, in a namespace or in none.
  ImageOf :: Name -> Maybe Name -> Name -> Resource 'Kept
  -- An image's snapshot.
  SnapshotOf :: Name -> Maybe Name -> Name -> Name -> Resource 'Kept
  -- A pool's RBD mirroring, a peer of it by its site, and an image's mirroring.
  PoolMirrorOf :: Name -> Resource 'Kept
  PoolPeerOf :: Name -> Name -> Resource 'Removable
  ImageMirrorOf :: Name -> Maybe Name -> Name -> Resource 'Kept
  -- A filesystem's mirroring, and a peer of it by its site.
  FsMirrorOf :: Name -> Resource 'Kept
  FsPeerOf :: Name -> Name -> Resource 'Removable
  -- A user of the RADOS gateway: closed, it is suspended and has no keys.
  GatewayUser :: Name -> Resource 'Closable
  -- An account of the gateway, by its ID, and a role, of an account or of none.
  AccountOf :: Text -> Resource 'Kept
  RoleOf :: Maybe Text -> Name -> Resource 'Removable
  -- A bucket of the gateway.
  BucketOf :: Name -> Resource 'Kept
  -- The gateways' realm with its zone group and zone.
  SiteOf :: Name -> Resource 'Kept
  -- An entry of a list that a service keeps.
  Entry :: Roster -> Text -> Resource 'Removable
  -- A user of the dashboard, and the dashboard's certificate with its key.
  BoardUser :: Name -> Resource 'Removable
  BoardCert :: Resource 'Kept

data Step :: Type where
  Create :: Resource c -> Step
  Update :: Resource c -> Step
  Retire :: Resource 'Removable -> Step
  -- The resource keeps its data and serves nobody.
  Shut :: Resource 'Closable -> Step
  -- An entity that the cluster has under a name that no declaration can
  -- have: it goes, as every entity that is not declared.
  Expel :: Text -> Step
  -- A monitor leaves the monitor map.
  Leave :: Name -> Step
  -- A pool that Ceph made itself gets its declared properties.
  AdjustExistingPool :: PoolName -> Step

-- The cluster as it is.
data Observed = Observed
  { entities :: Map Name (Text, Map Text Text),
    -- Entities with names that no declaration can have.
    strangers :: [Text],
    -- What the cluster could not tell of its services, and whether it told
    -- the gateway's users.
    unobserved :: [String],
    usersKnown :: Bool,
    -- The declared accounts that the gateway has, and the roles of those
    -- and of no account, once it told its users.
    accountsFound :: Map Text AccountFound,
    rolesFound :: Map (Maybe Text, Name) RoleFound,
    -- The declared buckets that are there: whether each keeps versions, as
    -- the gateway says it, and its policy.
    bucketsFound :: Map Name (Text, Maybe Value),
    options :: Map (Name, Name) Text,
    -- Declared options as Ceph itself writes their values, where it knows
    -- the option: a time as seconds, a size as bytes, a flag as true or false.
    normalOptions :: Map (Name, Name) Text,
    enabled :: [Name],
    alwaysOn :: [Name],
    -- Each pool as Ceph describes it, with the names of the CRUSH rules.
    poolsFound :: Map Name (KeyMap Value),
    -- Of the pools that Ceph made itself, those with declared properties.
    existingPoolsFound :: Map PoolName (KeyMap Value),
    rules :: Map Integer Text,
    slots :: Map Name Text,
    -- Whether each OSD is in, and whether it is up.
    slotStates :: Map Name (Bool, Bool),
    -- The class of each OSD that is in the CRUSH tree.
    slotClasses :: Map Name Text,
    profilesFound :: Map Name (Map Text Text),
    -- The release that the OSDs must run, the versions that they run, and
    -- this program's own.
    requiredRelease :: Text,
    osdVersions :: [Text],
    ownVersion :: Text,
    -- The subvolume groups and the subvolumes, with their sizes, of the
    -- filesystems that could tell them.
    groupsFound :: Map Name [Name],
    subvolumesFound :: Map (Name, Maybe Name, Name) (Maybe Integer),
    filesystemsFound :: Map Name Mounted,
    -- The namespaces and images of the declared pools that exist.
    namespacesFound :: Map Name [Name],
    imagesFound :: Map (Name, Maybe Name, Name) Integer,
    -- The snapshots, each with whether it is protected, of the images that
    -- told theirs.
    snapshotsFound :: Map (Name, Maybe Name, Name) (Map Name Bool),
    -- The mirroring of the pools that declare it: its mode, and its peers
    -- by their sites, each with its UUID, client and direction. The mode of
    -- each declared image that mirrors, where it does.
    poolMirrorsFound :: Map Name (Text, Map Name (Text, Text, Text)),
    imageMirrorsFound :: Map (Name, Maybe Name, Name) Text,
    -- The filesystems that told whether they are mirrored, and the peers of
    -- those that are, each with its UUID, client and filesystem.
    fsMirrorsKnown :: [Name],
    fsMirrorsFound :: Map Name (Map Name (Text, Text, Text)),
    gatewayUsers :: Map Name Account,
    -- The gateways' realms, zone groups and zones, when the declaration has a realm.
    siteFound :: Maybe SiteFound,
    -- The lists that the services told, each entry with whether it is in
    -- force, and which lists they could tell.
    rostersFound :: Map Roster (Map Text Bool),
    rostersKnown :: Roster -> Bool,
    -- The dashboard's users, and whether it has the declared certificate
    -- and key, when it told them.
    boardFound :: Maybe (Map Name BoardAccount, Bool),
    -- Whether the gateway has made its pools.
    gatewayPools :: Bool,
    members :: [Name],
    voting :: [Name]
  }

-- A filesystem as the cluster has it: whether it is up, with ranks to serve,
-- whether it refuses clients, its data pools, and its map.
data Mounted = Mounted {joinable :: Bool, refusing :: Bool, dataPoolsFound :: [Name], mdsMap :: KeyMap Value, served :: Bool, metadataFound :: Maybe Name}

-- A gateway user as the cluster has it, with its secret keys by their
-- access keys.
data Account = Account {accountName :: Text, accountEmail :: Text, accountBuckets :: Integer, suspended :: Bool, accountKeys :: Map Text Text, accountQuota :: Quota, accountBucketQuota :: Quota, accountOf :: Text, accountRoot :: Bool, accountSystem :: Bool}

-- An account as the gateway has it.
data AccountFound = AccountFound {foundTitle :: Text, foundMail :: Text, foundLimits :: Map Text Integer}

-- A role as the gateway has it.
data RoleFound = RoleFound {foundTrust :: Value, foundSession :: Integer, foundInline :: Map Text Value}

-- A quota of the gateway as it is: whether it holds, and its limits.
data Quota = Quota {enforced :: Bool, quotaBytes :: Integer, quotaObjects :: Integer}

closable :: Resource 'Closable -> Bool -> Bool -> Bool -> [Step]
closable resource declared present settled = case decideClosable declared present settled of
  ClosableNone -> []
  ClosableCreate -> [Create resource]
  ClosableUpdate -> [Update resource]
  Close -> [Shut resource]

removable :: Resource 'Removable -> Bool -> Bool -> Bool -> [Step]
removable resource declared present settled = case decideRemovable declared present settled of
  RemovableNone -> []
  RemovableCreate -> [Create resource]
  RemovableUpdate -> [Update resource]
  Remove -> [Retire resource]

kept :: Resource 'Kept -> Bool -> Bool -> Bool -> [Step]
kept resource declared present settled = case decideKept declared present settled of
  KeptNone -> []
  KeptCreate -> [Create resource]
  KeptUpdate -> [Update resource]

-- Every name of either side once.
both :: (Ord k) => Map k a -> Map k b -> [k]
both a b = S.toList (M.keysSet a <> M.keysSet b)

-- A pass has two parts. First the cluster itself, as the monitors tell it:
-- its entities, options, modules, OSDs, pools, filesystems and monitors.
-- Then RBD's images and the gateway's users, as their own programs tell
-- them once the first part is done.
data Part = OfCluster | OfServices

plan :: Part -> Declared -> Secrets -> Observed -> [Step]
plan part declared secrets observed = case part of
  OfCluster -> authSteps ++ map Expel (strangers observed) ++ slotSteps ++ releaseSteps ++ optionSteps ++ moduleSteps ++ profileSteps ++ ruleSteps ++ poolSteps ++ existingPoolSteps ++ filesystemSteps ++ take 1 leaving
  OfServices -> namespaceSteps ++ imageSteps False ++ snapshotSteps ++ imageSteps True ++ mirrorSteps ++ groupSteps ++ subvolumeSteps ++ fsMirrorSteps ++ rosterSteps False ++ boardSteps ++ siteSteps ++ accountSteps ++ userSteps ++ roleSteps ++ rosterSteps True ++ bucketSteps
  where
    grants = M.fromList [(m, g) | (name, g) <- M.toList (granted secrets), Just m <- [managed name]]
    held = M.fromList [(m, e) | (name, e) <- M.toList (entities observed), Just m <- [managed name]]
    automatic = M.filter isAllocated (slots observed)
    automaticEntities = S.fromList ["osd." <> nameText slot | slot <- M.keys automatic]
    authSteps =
      [ step
      | entity <- both grants held,
        nameText (managedName entity) `S.notMember` automaticEntities,
        let same = case (M.lookup entity grants, M.lookup entity held) of
              (Just g, Just (key', caps')) -> keyText (key g) == key' && M.mapKeys nameText (caps g) == caps'
              _ -> False,
        step <- removable (AuthEntity entity) (M.member entity grants) (M.member entity held) same
      ]
    slotSteps =
      [ step
      | slot <- M.keys (osds declared),
        let wanted' = M.lookup slot (osds declared)
            -- An OSD that is declared out is marked out. One that is out
            -- although declared in is marked in once it is up: Ceph marks an
            -- OSD out that stays down, so that others take its data.
            placed = case (osdOut <$> wanted', M.lookup slot (slotStates observed)) of
              (Just True, Just (True, _)) -> False
              (Just False, Just (False, True)) -> False
              _ -> True
            -- A declared class, of an OSD that is in the CRUSH tree.
            classed = case (wanted' >>= osdClass, M.lookup slot (slotClasses observed)) of
              (Just class', Just found) -> class' == found
              _ -> True,
        step <- kept (Slot slot) True (M.member slot (slots observed)) (M.lookup slot (slots observed) == fmap osdUuid wanted' && placed && classed)
      ]
    -- Ceph tells an option that is set for a mask alone, as `class:ssd`,
    -- under `global` with that mask.
    masked section = case parseName ("global/" <> nameText section) of
      Just whole | T.any (== ':') (nameText section), not (T.any (== '/') (nameText section)) -> whole
      _ -> section
    wanted = M.fromList [((masked section, option), v) | (section, set) <- M.toList (config declared), (option, v) <- M.toList set]
    normal = M.fromList [((masked section, option), v) | ((section, option), v) <- M.toList (normalOptions observed)]
    -- A measured capacity stays with its OSD, until the cluster has a declared
    -- one for that OSD among others, which the measured one would override. It
    -- goes with the OSD: another disk's may get the number.
    stays (section, option) = case measuredOn section option of
      Just slot -> M.member slot (slots observed) && not (any (covers slot . fst) (filter ((== option) . snd) (M.keys (M.intersection wanted (options observed)))))
      Nothing -> False
    covers slot section =
      let (masks, whose) = partition (T.any (== ':')) (T.splitOn "/" (nameText section))
          -- Where an OSD is, as for `host:a`, is not observed and counts as
          -- within: the log tells that a measurement goes, and would not tell
          -- that one overrides the declaration.
          within mask = maybe True (\class' -> M.lookup slot (slotClasses observed) == Just class') (T.stripPrefix "class:" mask)
       in all (`elem` ["global", "osd", "osd." <> nameText slot]) whose && all within masks
    optionSteps =
      [ step
      | at@(section, option) <- both wanted (options observed),
        M.member at wanted || not (stays at),
        step <- removable (Option section option) (M.member at wanted) (M.member at (options observed)) (maybe False id (sameSetting <$> M.lookup at wanted <*> M.lookup at (options observed)) || (M.member at normal && M.lookup at normal == M.lookup at (options observed)))
      ]
    switchable = filter (`notElem` alwaysOn observed) (enabled observed)
    moduleSteps =
      [ step
      | name <- S.toList (S.fromList (modules declared ++ switchable)),
        name `notElem` alwaysOn observed,
        step <- removable (Module name) (name `elem` modules declared) (name `elem` switchable) True
      ]
    poolSteps =
      [ step
      | (name, pool) <- M.toList (pools declared),
        let found = M.lookup name (poolsFound observed),
        step <- kept (PoolOf name) True (isJust found) (maybe False (not . poolDiffers (rules observed) pool) found)
      ]
    existingPoolSteps =
      [ AdjustExistingPool name
      | (name, wanted') <- M.toList (existingPoolProperties declared),
        Just found <- [M.lookup name (existingPoolsFound observed)],
        not (null (changedProperties (rules observed) wanted' found))
      ]
    filesystemSteps =
      [ step
      | name <- both (filesystems declared) (filesystemsFound observed),
        let wanted' = M.lookup name (filesystems declared)
            found = M.lookup name (filesystemsFound observed)
            settled = case (wanted', found) of
              (Just fs, Just mounted) -> not (filesystemDiffers fs mounted)
              (Nothing, Just mounted) -> not (joinable mounted) && refusing mounted
              _ -> False,
        step <- closable (FilesystemOf name) (isJust wanted') (isJust found) settled
      ]
    ruleSteps = [step | name <- M.keys (crushRules declared), step <- kept (CrushRuleOf name) True (nameText name `elem` M.elems (rules observed)) True]
    profileSteps =
      [ step
      | (name, wanted') <- M.toList (profiles declared),
        let found = M.lookup name (profilesFound observed),
        step <- kept (ProfileOf name) True (isJust found) (maybe False (\have -> and [M.lookup (nameText k) have == Just v | (k, v) <- M.toList wanted']) found)
      ]
    -- Once every OSD runs this program's release, the cluster requires it.
    releaseSteps =
      [ step
      | Just release <- [releaseOf (ownVersion observed)],
        not (null (osdVersions observed)),
        all ((== build (ownVersion observed)) . build) (osdVersions observed),
        -- Also those that are down: the cluster counts the versions of
        -- the OSDs that are up, and an older one could not come back.
        and [maybe False snd (M.lookup slot (slotStates observed)) | slot <- M.keys (osds declared) ++ M.keys automatic],
        step <- kept (OsdRelease release) True True (requiredRelease observed == nameText release)
      ]
    groupSteps =
      [ step
      | (name, fs) <- M.toList (filesystems declared),
        Just found <- [M.lookup name (groupsFound observed)],
        group <- subvolumeGroups fs,
        step <- kept (GroupOf name group) True (group `elem` found) True
      ]
    subvolumeSteps =
      [ step
      | (name, fs) <- M.toList (filesystems declared),
        Just groups <- [M.lookup name (groupsFound observed)],
        subvolume <- subvolumes fs,
        maybe True (`elem` groups) (subvolumeGroup subvolume),
        let found = M.lookup (name, subvolumeGroup subvolume, subvolumeName subvolume) (subvolumesFound observed),
        step <- kept (SubvolumeOf name (subvolumeGroup subvolume) (subvolumeName subvolume)) True (isJust found) (maybe True (\bytes -> found == Just (if bytes == 0 then Nothing else Just bytes)) (subvolumeSize subvolume))
      ]
    -- Of pools that told theirs: a new pool's follow in the next pass.
    present pool = M.member pool (namespacesFound observed)
    namespaceSteps =
      [ step
      | (pool, declared') <- M.toList (rbd declared),
        present pool,
        namespace <- namespaces declared',
        step <- kept (NamespaceOf pool namespace) True (namespace `elem` M.findWithDefault [] pool (namespacesFound observed)) True
      ]
    -- First the images that are no clones, then the snapshots, then the
    -- clones: a clone's snapshot is declared with its image.
    imageSteps clones =
      [ step
      | (pool, declared') <- M.toList (rbd declared),
        present pool,
        image <- images declared',
        isJust (imageParent image) == clones,
        maybe True (`elem` M.findWithDefault [] pool (namespacesFound observed)) (imageNamespace image),
        let found = M.lookup (pool, imageNamespace image, imageName image) (imagesFound observed),
        step <- kept (ImageOf pool (imageNamespace image) (imageName image)) True (isJust found) (found == Just (size image))
      ]
    -- A snapshot is taken once, of the image as it then is, and stays. Of
    -- an image that told its snapshots, or of one that this pass makes.
    snapshotSteps =
      [ step
      | (pool, declared') <- M.toList (rbd declared),
        present pool,
        image <- images declared',
        maybe True (`elem` M.findWithDefault [] pool (namespacesFound observed)) (imageNamespace image),
        let at = (pool, imageNamespace image, imageName image)
            exists = M.member at (imagesFound observed),
        if exists then M.member at (snapshotsFound observed) else not (isJust (imageParent image)),
        snapshot <- imageSnapshots image,
        let found = M.lookup at (snapshotsFound observed) >>= M.lookup (snapshotName snapshot),
        step <- kept (SnapshotOf pool (imageNamespace image) (imageName image) (snapshotName snapshot)) True (isJust found) (not (snapshotProtected snapshot) || found == Just True)
      ]
    -- A pool's mirroring once it is told, its peers once it mirrors, and
    -- the mirroring of its images that are there. An image's mirroring is
    -- never turned off: the other cluster would then remove its copy.
    mirrorSteps =
      concat
        [ kept (PoolMirrorOf pool) True (mode /= "disabled") (mode == mirrorMode wanted')
            ++ concat
              [ removable (PoolPeerOf pool site) (isJust peer) (isJust found') settled
              | mode /= "disabled",
                site <- both (mirrorPeers wanted') peers,
                let peer = M.lookup site (mirrorPeers wanted')
                    found' = M.lookup site peers
                    settled = case (peer, found') of
                      (Just p, Just (_, client, direction)) -> peerClient p == client && peerDirection p == direction
                      _ -> False
              ]
            ++ concat
              [ kept (ImageMirrorOf pool (imageNamespace image) (imageName image)) True (isJust found) (found == Just mode')
              | mode /= "disabled",
                image <- images declared',
                Just mode' <- [imageMirroring image],
                let at = (pool, imageNamespace image, imageName image),
                M.member at (imagesFound observed),
                let found = M.lookup at (imageMirrorsFound observed)
              ]
        | (pool, declared') <- M.toList (rbd declared),
          Just wanted' <- [poolMirroring declared'],
          Just (mode, peers) <- [M.lookup pool (poolMirrorsFound observed)]
        ]
    -- A filesystem's mirroring, and its peers once it mirrors.
    fsMirrorSteps =
      concat
        [ kept (FsMirrorOf name) True (isJust found) True
            ++ concat
              [ removable (FsPeerOf name site) (isJust peer) (isJust found') settled
              | Just peers <- [found],
                site <- both wanted' peers,
                let peer = M.lookup site wanted'
                    found' = M.lookup site peers
                    settled = case (peer, found') of
                      (Just p, Just (_, client, fs')) -> fsPeerClient p == client && nameText (fsPeerFs p) == fs'
                      _ -> False
              ]
        | (name, fs) <- M.toList (filesystems declared),
          Just wanted' <- [fsMirroring fs],
          name `elem` fsMirrorsKnown observed,
          let found = M.lookup name (fsMirrorsFound observed)
        ]
    -- The entries of the lists that could be told. A directory's schedules
    -- are added before others go, and its retention is set while it has
    -- schedules: the manager keeps a retention with them, and drops it
    -- with the last one.
    rosterSteps gateway =
      let steps =
            [ (roster', step)
            | roster' <- both (rosters declared) (rostersFound observed),
              rostersKnown observed roster',
              ofGateway roster' == gateway,
              let wanted' = M.findWithDefault [] roster' (rosters declared)
                  found = M.findWithDefault M.empty roster' (rostersFound observed),
              entry <- S.toList (S.fromList wanted' <> M.keysSet found),
              step <- removable (Entry roster' entry) (entry `elem` wanted') (M.member entry found) (M.findWithDefault False entry found)
            ]
          ofGateway roster' = case roster' of
            UserPolicies _ -> True
            _ -> False
          schedules roster' = case roster' of
            SnapSchedules _ _ -> True
            _ -> False
          retires step = case step of
            Retire _ -> True
            _ -> False
       in [step | (roster', step) <- steps, not (schedules roster'), retires step]
            ++ [step | (roster', step) <- steps, schedules roster', not (retires step)]
            ++ [step | (roster', step) <- steps, schedules roster', retires step]
            ++ [step | (roster', step) <- steps, not (schedules roster'), not (retires step)]
    -- The dashboard has exactly the declared users, when any is declared:
    -- without one, its users are kept elsewhere.
    boardSteps =
      [ step
      | Just board <- [dashboard declared],
        Just (found, certified) <- [boardFound observed],
        step <-
          concat
            [ removable (BoardUser user) (isJust wanted') (isJust have) settled
            | not (M.null (dashboardUsers board)),
              user <- both (dashboardUsers board) found,
              let wanted' = M.lookup user (dashboardUsers board)
                  have = M.lookup user found
                  settled = case (wanted', have) of
                    (Just w, Just h) ->
                      Just (boardHash h) == M.lookup user (dashboardHashes secrets)
                        && sort (map nameText (userRoles w)) == sort (boardRoles h)
                        && userEnabled w == boardEnabled h
                        && maybe True ((== boardName h) . Just) (userName w)
                        && maybe True ((== boardEmail h) . Just) (userEmail w)
                    _ -> False
            ]
            ++ kept BoardCert True True certified
      ]
    -- The realm, zone group and zone exist under their names, have what the
    -- declaration sets in them, and the realm's period has taken that.
    siteSteps =
      [ step
      | Just site <- [rgwSite declared],
        Just found <- [siteFound observed],
        let present' = nameText (siteRealm site) `elem` realmsFound found && isJust (zonegroupNow found) && isJust (zoneNow found)
            settled = case (zonegroupNow found, zoneNow found) of
              (Just group, Just zone') ->
                merged (zonegroupSettings site) group == group && keyed site secrets (merged (zoneSettings site) zone') == zone' && reachable site group && committed found == Just (siteStamp site group zone') && all (ofRealm (realmIdFound found)) [group, zone']
              _ -> False,
        step <- kept (SiteOf (siteRealm site)) True present' settled
      ]
    accountSteps =
      [ step
      | usersKnown observed,
        (account, wanted') <- M.toList (rgwAccounts declared),
        let found = M.lookup account (accountsFound observed)
            settled = case found of
              Just have ->
                accountTitle wanted' == foundTitle have
                  && maybe True (== foundMail have) (accountMail wanted')
                  && and [M.lookup limit (foundLimits have) == Just count | (limit, count) <- M.toList (accountLimits wanted')]
              Nothing -> False,
        step <- kept (AccountOf account) True (isJust found) settled
      ]
    -- A role lets who may take it act: one that is not declared goes, of
    -- the accounts, or of no account, that declare some roles. Elsewhere
    -- roles are made by hand, or through IAM, and stay.
    roleSteps =
      [ step
      | usersKnown observed,
        let wanted' = M.fromList [((roleAccount role, roleName role), role) | role <- rgwRoles declared],
        at@(account, name) <- both wanted' (rolesFound observed),
        -- A new account's roles follow it.
        maybe True (`M.member` accountsFound observed) account,
        account `elem` map roleAccount (rgwRoles declared),
        let settled = case (M.lookup at wanted', M.lookup at (rolesFound observed)) of
              (Just role, Just have) -> roleTrust role == foundTrust have && maybe True (== foundSession have) (roleSession role) && roleInline role == foundInline have
              _ -> False,
        step <- removable (RoleOf account name) (M.member at wanted') (M.member at (rolesFound observed)) settled
      ]
    -- A bucket is made by its user, and has its declared policy, or none,
    -- and its declared versioning; that is left when it is not declared.
    bucketSteps =
      [ step
      | usersKnown observed,
        (name, wanted') <- M.toList (rgwBuckets declared),
        let found = M.lookup name (bucketsFound observed)
            settled = case found of
              Just (versions, policy) ->
                maybe True (\on -> versions == (if on then "enabled" else "suspended") || (not on && versions == "off")) (bucketVersioning wanted')
                  && bucketPolicy wanted' == policy
              Nothing -> False,
        step <- kept (BucketOf name) True (isJust found) settled
      ]
    userSteps =
      [ step
      | usersKnown observed,
        uid <- both (rgwUsers declared) (gatewayUsers observed),
        let wanted' = M.lookup uid (rgwUsers declared)
            found = M.lookup uid (gatewayUsers observed)
            settled = case (wanted', found) of
              (Just user, Just account) -> not (userDiffers user (wantedKeys secrets uid) account)
              (Nothing, Just account) -> suspended account && M.null (accountKeys account)
              _ -> False,
        step <- closable (GatewayUser uid) (isJust wanted') (isJust found) settled
      ]
    -- One monitor at a time: the next pass sees the map without it. The
    -- kernel says which may leave: one that has stopped, or one of two.
    leaving =
      [ Leave member
      | member <- members observed,
        member `notElem` mons declared,
        leaves (fromIntegral (length (voting observed))) (fromIntegral (length (members observed))) (member `elem` voting observed)
      ]

-- What the cluster has and keeps although nothing declares it, by kind.
undeclared :: Declared -> Observed -> [(Text, [Name])]
undeclared declared observed =
  [ ("pool", filter (`M.notMember` pools declared) (M.keys (poolsFound observed))),
    ("filesystem", filter (`M.notMember` filesystems declared) (M.keys (filesystemsFound observed))),
    ("gateway user", filter (`M.notMember` rgwUsers declared) (M.keys (gatewayUsers observed))),
    ("osd", filter (`M.notMember` osds declared) (M.keys (M.filter (not . isAllocated) (slots observed))))
  ]

-- A gateway user's declared keys: secret keys by access keys.
wantedKeys :: Secrets -> Name -> Map Text Text
wantedKeys secrets uid = M.fromList [(nameText access, secretKeyText secret) | (access, secret) <- M.toList (M.findWithDefault M.empty uid (rgwKeys secrets))]

userDiffers :: RgwUser -> Map Text Text -> Account -> Bool
userDiffers user keys account =
  suspended account
    || displayName user /= accountName account
    || maybe False (/= accountEmail account) (email user)
    || maybe False (/= accountBuckets account) (maxBuckets user)
    || keys /= accountKeys account
    || maybe False (`quotaDiffers` accountQuota account) (userQuota user)
    || maybe False (`quotaDiffers` accountBucketQuota account) (bucketQuota user)
    || userSystem user /= accountSystem account
    -- A user is moved into its declared account, and out of none.
    || maybe False (\wanted -> wanted /= accountOf account || userRoot user /= accountRoot account) (userAccount user)

-- Whether a filesystem differs from its declaration: in its settings, in a
-- data pool that it lacks, or in that it is closed.
filesystemDiffers :: Filesystem -> Mounted -> Bool
filesystemDiffers fs mounted =
  (not (joinable mounted) && not (wantsDown fs)) || (refusing mounted && not (wantsRefusal fs)) || not (null (missingDataPools fs mounted)) || not (null (changedSettings fs mounted)) || poolsMismatch fs mounted

missingDataPools :: Filesystem -> Mounted -> [Name]
missingDataPools fs mounted = filter (`notElem` dataPoolsFound mounted) (dataPools fs)

changedSettings :: Filesystem -> Mounted -> [(Name, Text)]
changedSettings fs mounted =
  -- A filesystem that is declared down has no ranks, whatever it declares
  -- for when it is up.
  [(name, want) | (name, want) <- M.toList (fsProperties fs), not (wantsDown fs && nameText name == "max_mds"), not (maybe False (sameDeclared want) (current (K.fromText (nameText name))))]
  where
    -- A filesystem that is down has no ranks to serve.
    current "down" = Just (if joinable mounted then "false" else "true")
    current key = case KM.lookup key (mdsMap mounted) of
      Just v -> shownValue v
      Nothing -> case KM.lookup "flags_state" (mdsMap mounted) of
        Just (Object flags) -> KM.lookup key flags >>= shownValue
        _ -> Nothing

-- Whether a pool differs from its declaration, in what can be changed.
poolDiffers :: Map Integer Text -> Pool -> KeyMap Value -> Bool
poolDiffers ruleNames pool found = not (null (changedProperties ruleNames (properties pool) found)) || not (null (missingApplications pool found)) || not (null (changedQuota pool found))

changedProperties :: Map Integer Text -> Map Name Text -> KeyMap Value -> [(Name, Text)]
changedProperties ruleNames wanted' found =
  -- An option that the pool does not have is as declared when the declared
  -- value is zero or `unset`: Ceph takes such an option away.
  [(name, want) | (name, want) <- M.toList wanted', not (maybe (sameValue want "0" || want == "unset") (same want) (current (nameText name)))]
  where
    flags = case KM.lookup "flags_names" found of
      Just (String listed) -> T.splitOn "," listed
      _ -> []
    -- The numbers that the cluster is to reach, which it nears step by step.
    aliases = [("pg_num", "pg_num_target"), ("pgp_num", "pg_placement_num_target")]
    flagNames = [("allow_ec_overwrites", "ec_overwrites"), ("allow_ec_optimizations", "ec_optimizations")] ++ [(f, f) | f <- ["nodelete", "nopgchange", "nosizechange", "noscrub", "nodeep-scrub", "bulk", "hashpspool", "write_fadvise_dontneed", "eio"]]
    current :: Text -> Maybe Text
    current "crush_rule" = case KM.lookup "crush_rule" found of
      Just (Number n) | Right rule <- (floatingOrInteger n :: Either Double Integer) -> M.lookup rule ruleNames
      _ -> Nothing
    current name
      | Just flag <- lookup name flagNames = Just (if flag `elem` flags then "true" else "false")
      | Just v <- lookup name aliases >>= \alias -> KM.lookup (K.fromText alias) found = shown v
      | Just v <- KM.lookup (K.fromText (if name == "pgp_num" then "pg_placement_num" else name)) found = shown v
      | Just (Object set) <- KM.lookup "options" found = KM.lookup (K.fromText name) set >>= shown
      | otherwise = Nothing
    shown = shownValue
    -- A flag is on or off, also when it is declared as 1 or 0.
    same = sameDeclared

-- A value of Ceph's JSON as the text that its commands take.
shownValue :: Value -> Maybe Text
shownValue (String s) = Just s
shownValue (Bool b) = Just (if b then "true" else "false")
shownValue (Number n) = Just $ case (floatingOrInteger n :: Either Double Integer) of
  Right whole -> T.pack (show whole)
  Left real -> T.pack (show real)
shownValue _ = Nothing

-- The same text, or the same number.
sameValue :: Text -> Text -> Bool
sameValue want have =
  want == have || case (double want, double have) of
    (Right (a, ""), Right (b, "")) -> a == b
    _ -> False

missingApplications :: Pool -> KeyMap Value -> [(Name, [(Name, Text)])]
missingApplications pool found =
  [ (app, missing)
  | (app, metadata) <- M.toList (application pool),
    let have = case KM.lookup "application_metadata" found of
          Just (Object apps) -> KM.lookup (K.fromText (nameText app)) apps
          _ -> Nothing
        missing = [(k, v) | (k, v) <- M.toList metadata, (have >>= value' k) /= Just (String v)],
    have == Nothing || not (null missing)
  ]
  where
    value' k (Object set) = KM.lookup (K.fromText (nameText k)) set
    value' _ _ = Nothing

describeStep :: Step -> String
describeStep step = case step of
  Create resource -> "create " ++ described resource
  Update resource -> "update " ++ described resource
  Retire resource -> "remove " ++ described resource
  Shut resource -> "close " ++ described resource
  Leave name -> "remove monitor " ++ nameString name
  AdjustExistingPool name -> "set properties of the pool " ++ T.unpack (poolNameText name)
  Expel raw -> "remove entity " ++ T.unpack raw
  where
    described :: Resource c -> String
    described (AuthEntity entity) = "entity " ++ nameString (managedName entity)
    described (Option section option) = "option " ++ nameString section ++ " " ++ nameString option
    described (Module name) = "manager module " ++ nameString name
    described (PoolOf name) = "pool " ++ nameString name
    described (CrushRuleOf name) = "CRUSH rule " ++ nameString name
    described (ProfileOf name) = "erasure code profile " ++ nameString name
    described (OsdRelease name) = "required OSD release " ++ nameString name
    described (GroupOf fs group) = "subvolume group " ++ nameString fs ++ "/" ++ nameString group
    described (SubvolumeOf fs group name) = "subvolume " ++ nameString fs ++ "/" ++ maybe "" ((++ "/") . nameString) group ++ nameString name
    described (Slot name) = "osd." ++ nameString name
    described (GatewayUser uid) = "gateway user " ++ nameString uid
    described (AccountOf account) = "gateway account " ++ T.unpack account
    described (BucketOf bucket) = "bucket " ++ nameString bucket
    described (RoleOf account role) = "gateway role " ++ maybe "" ((++ "/") . T.unpack) account ++ nameString role
    described (Entry (UserPolicies uid) entry) = "policy " ++ T.unpack entry ++ " of the gateway user " ++ nameString uid
    described (SiteOf realm) = "gateway realm " ++ nameString realm
    described (BoardUser user) = "dashboard user " ++ nameString user
    described BoardCert = "dashboard certificate"
    described (Entry (SnapSchedules fs path) entry) = "snapshot schedule " ++ T.unpack entry ++ " of " ++ nameString fs ++ ":" ++ T.unpack path
    described (Entry (SnapRetention fs path) entry) = "snapshot retention " ++ T.unpack entry ++ " of " ++ nameString fs ++ ":" ++ T.unpack path
    described (Entry (TrashPurge spec) entry) = "trash purge schedule " ++ T.unpack entry ++ " of " ++ T.unpack spec
    described (FilesystemOf name) = "filesystem " ++ nameString name
    described (NamespaceOf pool namespace) = "RBD namespace " ++ nameString pool ++ "/" ++ nameString namespace
    described (ImageOf pool namespace name) = "RBD image " ++ nameString pool ++ "/" ++ maybe "" ((++ "/") . nameString) namespace ++ nameString name
    described (SnapshotOf pool namespace name snapshot) = "RBD snapshot " ++ nameString pool ++ "/" ++ maybe "" ((++ "/") . nameString) namespace ++ nameString name ++ "@" ++ nameString snapshot
    described (PoolMirrorOf pool) = "RBD mirroring of " ++ nameString pool
    described (PoolPeerOf pool site) = "RBD mirroring peer " ++ nameString site ++ " of " ++ nameString pool
    described (ImageMirrorOf pool namespace name) = "RBD mirroring of " ++ nameString pool ++ "/" ++ maybe "" ((++ "/") . nameString) namespace ++ nameString name
    described (FsMirrorOf fs) = "mirroring of the filesystem " ++ nameString fs
    described (FsPeerOf fs site) = "mirroring peer " ++ nameString site ++ " of the filesystem " ++ nameString fs
    described (Entry (MirrorSchedules spec) entry) = "mirror snapshot schedule " ++ T.unpack entry ++ " of " ++ T.unpack spec
    described (Entry (MirrorDirectories fs) entry) = "mirrored directory " ++ T.unpack entry ++ " of " ++ nameString fs

-- A declared quota holds when it is enforced with the declared limits.
quotaDiffers :: Limits -> Quota -> Bool
quotaDiffers limits quota =
  not (enforced quota) || maybe False (/= quotaBytes quota) (maxBytes limits) || maybe False (/= quotaObjects quota) (maxObjects limits)

-- A pool's declared limits that the cluster does not have, as `ceph osd pool
-- set-quota` names them.
changedQuota :: Pool -> KeyMap Value -> [(Text, Integer)]
changedQuota pool found =
  [ (name, want)
  | (name, key, Just want) <- [("max_bytes", "quota_max_bytes", maxBytes (poolQuota pool)), ("max_objects", "quota_max_objects", maxObjects (poolQuota pool))],
    (KM.lookup key found >>= shownValue) /= Just (T.pack (show want))
  ]

-- The release's name in a version as Ceph prints it:
-- "ceph version 20.2.4 (<commit>) tentacle (stable)"; a daemon tells more
-- of its build at the end.
releaseOf :: Text -> Maybe Name
releaseOf version = case T.words version of
  "ceph" : "version" : _ : _ : release : _ -> parseName release
  _ -> Nothing

-- The release and commit of a version.
build :: Text -> Text
build = T.unwords . take 5 . T.words

-- Whether the declaration itself has the filesystem refuse clients.
wantsRefusal :: Filesystem -> Bool
wantsRefusal fs = or [nameText name == "refuse_client_session" && value `elem` ["true", "1"] | (name, value) <- M.toList (fsProperties fs)]

-- Whether the filesystem has another metadata pool or default data pool than
-- declared: neither changes for a filesystem that exists.
poolsMismatch :: Filesystem -> Mounted -> Bool
poolsMismatch fs mounted =
  maybe False (/= metadataPool fs) (metadataFound mounted)
    || case (dataPools fs, dataPoolsFound mounted) of
      (wanted : _, found : _) -> wanted /= found
      _ -> False

-- Whether the declaration itself has the filesystem down.
wantsDown :: Filesystem -> Bool
wantsDown fs = or [nameText name == "down" && value `elem` ["true", "1"] | (name, value) <- M.toList (fsProperties fs)]

-- The OSD of an option that is the capacity which that OSD measures of its disk
-- when it starts without one, and stores under its own section for its later
-- starts.
measuredOn :: Name -> Name -> Maybe Name
measuredOn section option
  | nameText option `elem` ["osd_mclock_max_capacity_iops_hdd", "osd_mclock_max_capacity_iops_ssd"],
    Just number <- T.stripPrefix "osd." (nameText section),
    T.all isDigit number =
      parseName number
  | otherwise = Nothing

-- The same value of an option: Ceph tells a size in bytes, however it was
-- set.
sameSetting :: Text -> Text -> Bool
sameSetting want have = sameValue want have || (isJust (bytes want) && bytes want == bytes have)
  where
    bytes :: Text -> Maybe Integer
    bytes raw = case decimal raw of
      Right (n, unit) -> (n *) <$> lookup (T.toUpper (T.dropWhileEnd (`elem` ("iIbB" :: String)) unit)) [("", 1), ("K", 2 ^ (10 :: Int)), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int)), ("T", 2 ^ (40 :: Int))]
      Left _ -> Nothing

-- The gateways' site as the cluster has it: the names of its realms, zone
-- groups and zones, the declared zone group and zone as the gateway tells
-- them, and the stamp of what the realm's period took last.
data SiteFound = SiteFound {realmsFound :: [Text], zonegroupsFound :: [Text], zonesFound :: [Text], zonegroupNow :: Maybe Value, zoneNow :: Maybe Value, committed :: Maybe Text, realmIdFound :: Maybe Text}

-- What the declaration sets, in what the cluster has: fields of objects one
-- by one; lists of entries with a name, as placement targets, entry by
-- entry, with new ones added; anything else as declared.
merged :: Value -> Value -> Value
-- An empty list that the cluster does not have either sets nothing: the
-- gateway leaves such a field out.
merged (Object want) (Object have) = Object (KM.unionWith (\h w -> merged w h) have (KM.filterWithKey (\k v -> KM.member k have || v /= toJSON ([] :: [Value])) want))
merged (Array want) (Array have)
  -- An empty list names nothing to set: what the cluster has stays.
  | null want = Array have
  -- A list of plain values, as of storage classes, is the same in any order:
  -- the gateway keeps its own.
  | all plain (toList want ++ toList have), sort (toList want) == sort (toList have) = Array have
  | Just field <- named' = toJSON ([maybe h (`merged` h) (lookup (identity field h) wanted') | h <- toList have, let { wanted' = [(identity field w, w) | w <- toList want] }] ++ [w | w <- toList want, identity field w `notElem` map (identity field) (toList have)])
  where
    plain (Object _) = False
    plain (Array _) = False
    plain _ = True
    -- The field that names the entries of both lists.
    named' = case [field | field <- ["key", "name", "id"], all (has field) (toList want ++ toList have)] of
      field : _ | not (null want) -> Just field
      _ -> Nothing
    has field (Object o) = KM.member field o
    has _ _ = False
    identity field (Object o) = KM.lookup field o
    identity _ _ = Nothing
merged want _ = want

-- A stamp of a zone group and zone.
siteStamp :: Site -> Value -> Value -> Text
siteStamp site group zone' = T.pack (show (hashWith SHA256 (BL.toStrict (encode [own, zone']))))
  where
    -- A zone that is not the master's has its own entry of the zone group:
    -- the rest of it is the master's, which the gateways take with the
    -- master's periods.
    own = case (siteMaster site, group) of
      (Just _, Object o) | Just (Array zones) <- KM.lookup "zones" o -> toJSON [z | z@(Object entry) <- toList zones, KM.lookup "name" entry == Just (String (nameText (zone site)))]
      _ -> group

-- Whether a zone group or zone is of the realm with this id.
ofRealm :: Maybe Text -> Value -> Bool
ofRealm (Just realm) (Object o) = KM.lookup "realm_id" o == Just (String realm)
ofRealm _ _ = False

-- A declared value and the cluster's: a flag is on or off, also when it is
-- declared as 1 or 0; a size is the same in bytes.
sameDeclared :: Text -> Text -> Bool
sameDeclared want have
  | have `elem` ["true", "false"], Just on <- lookup want [("true", True), ("1", True), ("false", False), ("0", False)] = on == (have == "true")
  | otherwise = sameSetting want have

-- A user as the dashboard has it: the hash of its password, its roles,
-- whether it may sign in, and its name and address.
data BoardAccount = BoardAccount {boardHash :: Text, boardRoles :: [Text], boardEnabled :: Bool, boardName :: Maybe Text, boardEmail :: Maybe Text}

-- A policy as it is given to the gateway, which keeps the text.
policyText :: Value -> Text
policyText = TE.decodeUtf8Lenient . BL.toStrict . encode

-- A bucket as the gateway's administration names it: with the tenant of
-- its user, if that has one.
bucketSpec :: Name -> RgwBucket -> Text
bucketSpec name bucket = case T.breakOn "$" (nameText (bucketOwner bucket)) of
  (tenant, rest) | not (T.null rest) -> tenant <> "/" <> nameText name
  _ -> nameText name

-- A zone as declared, with its system key, when it has one.
keyed :: Site -> Secrets -> Value -> Value
keyed site secrets found = case (found, systemAccess site, systemSecret secrets) of
  (Object o, Just access, Just secret) -> Object (KM.insert "system_key" (toJSON (KM.fromList [("access_key", String access), ("secret_key", String (secretKeyText secret))])) o)
  _ -> found

-- Whether the zone group names the zone's declared endpoints, and, of the
-- realm's master zone, has them as its own.
reachable :: Site -> Value -> Bool
reachable site group = null (zoneEndpoints site) || (zoneEndpointsIn site group == Just (zoneEndpoints site) && (isJust (siteMaster site) || groupEndpoints group == zoneEndpoints site))

-- The endpoints of the zone in the zone group, and of the zone group.
zoneEndpointsIn :: Site -> Value -> Maybe [Text]
zoneEndpointsIn site (Object o) = case KM.lookup "zones" o of
  Just (Array zones) -> listToMaybe [listed | Object z <- toList zones, KM.lookup "name" z == Just (String (nameText (zone site))), let listed = texts (KM.lookup "endpoints" z)]
  _ -> Nothing
zoneEndpointsIn _ _ = Nothing

groupEndpoints :: Value -> [Text]
groupEndpoints (Object o) = texts (KM.lookup "endpoints" o)
groupEndpoints _ = []

texts :: Maybe Value -> [Text]
texts (Just (Array listed)) = [t | String t <- toList listed]
texts _ = []
