{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- netd's side of shared values. netd alone writes each workload's directory
-- below /var/lib/idr-mesh/shared, as root, from the values the agent delivers and
-- the workload's configuration. Below the directory of the workload's mesh and
-- service ID, <prefix with dashes>-<id>:
--
-- \* values/<service id>/<name>.json, the values that the workload follows, of
--   its own service and of the peers it reads;
-- \* trust/<service id>/<name>.pem, the certificates of each trusted value alone;
-- \* trust/spiffe.json, each service's trusted `ca` value as the authority
--   for its SPIFFE trust domain, <service id>.mesh;
-- \* certs/ca-certificates.crt, the system's certificates followed by those of
--   the values it trusts, with ca-bundle.crt linking to it;
-- \* proposals, where root proposes values and the agent's group takes them.
--
-- The directories of other IDs, as before the workload's service changed, go.
-- netd records the certificates of each trusted value in its own directory, so
-- it rebuilds the bundle without the agent: when the workload starts, without
-- the values it no longer trusts, and when the configuration or the system's
-- certificates change.
module IDR.Mesh.Netd.Shared
  ( prepare,
    deliver,
    reload,
    refresh,
    remove,
    stale,
    prepareWorkload,
    trustedFingerprints,
    Labels,
    labels,
    further,
    describePeers,
    describeLeases,
    Trusted,
    trusts,
    recorded,
    checkDelivery,
    received,
    granted,
    writeRecord,
    trustFiles,
    certificateNames,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf, nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.X509 qualified as X509
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.Certificate qualified as Certificate
import IDR.Common.MeshValue (Stored (..), fileVersion)
import IDR.Common.Process (ChildStderr (CloseStderr), callChild, readProcessBytes)
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Apply qualified as Apply
import IDR.Mesh.Common
  ( atomicWriteWithMode,
    describe,
    encodeState,
    listIfPresent,
    logLine,
    optionalFile,
    readOptionalFile,
    readRegularFile,
    readSaved,
    readState,
    removeIfExists,
    touch,
    trySync,
  )
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd (Request (Prepare, Started), appliedDirectory, requestWithin)
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.PeerData (InstanceName, MeshPrefix, ServiceId, instanceNameText, serviceIdText)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Sharing
import System.Directory (createDirectory, doesDirectoryExist, doesFileExist, removePathForcibly)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeFileName, (<.>), (</>))
import System.Posix.Files
  ( createSymbolicLink,
    getSymbolicLinkStatus,
    isDirectory,
    isSymbolicLink,
    readSymbolicLink,
    rename,
    setFileMode,
    setOwnerAndGroup,
  )
import System.Posix.Types (FileMode, GroupID)
import System.Posix.User (getGroupEntryForName, groupID)

-- What netd last wrote for a workload: its mesh and service ID, and the
-- certificates of each trusted value that the agent delivered.
data Record = Record
  { recordPrefix :: MeshPrefix,
    recordService :: ServiceId,
    recordTrusted :: [Trusted]
  }
  deriving (Generic)

instance ToJSON Record

instance FromJSON Record

data Trusted = Trusted
  { trustedOwner :: ServiceId,
    trustedName :: Text,
    trustedCertificates :: [Text]
  }
  deriving (Eq, Generic)

instance ToJSON Trusted

instance FromJSON Trusted

-- See `encodeState`.
recordVersion :: Int
recordVersion = 1

recordFile :: String -> FilePath
recordFile name = appliedDirectory name </> "shared.json"

-- Present from before a followed value changes until the workload's reload
-- is requested, so that a request lost to a crash is made again.
reloadMarker :: String -> FilePath
reloadMarker name = appliedDirectory name </> "reload"

systemBundle :: FilePath
systemBundle = "/etc/ssl/certs/ca-certificates.crt"

identity :: Inventory.Service -> (MeshPrefix, ServiceId)
identity service = (Inventory.ipv6Prefix service, Inventory.id service)

-- The directory of the workload's current mesh and service ID.
home :: String -> Inventory.Service -> FilePath
home name service = uncurry (identityDirectory name) (identity service)

declaredValues :: Map ServiceId [Text] -> [(ServiceId, Text)]
declaredValues declared = [(peer, value) | (peer, values) <- Map.toList declared, value <- values]

-- The values the workload sees: of its own service, and of the peers it reads.
follows :: Inventory.Service -> Set (ServiceId, Text)
follows service =
  Set.fromList (map (Inventory.id service,) (Inventory.shared service) ++ declaredValues (Inventory.reading service))

trusts :: Inventory.Service -> Set (ServiceId, Text)
trusts = Set.fromList . declaredValues . Inventory.trust

trustedBy :: Inventory.Service -> Trusted -> Bool
trustedBy service t = Set.member (trustedOwner t, trustedName t) (trusts service)

-- Before the workload starts: values it no longer follows go, and the bundle
-- keeps only the certificates of values it still trusts, with the system's
-- current ones. A deployment also runs this for a running workload, which is
-- then reloaded as after a refresh. Returns whether the reload is due.
prepare :: String -> Inventory.Service -> IO Bool
prepare name service = do
  trusted <- ensure name service
  describeAtStart name service
  let directory = home name service
      wanted = Set.map valueFile (follows service)
  files <- Map.keysSet <$> presentValues directory
  marked <- mark name service (not (files `Set.isSubsetOf` wanted))
  _ <- removeUnfollowed directory (follows service)
  rebuild name service trusted
  pure marked

-- Writes the delivered values that the workload follows, removes those it
-- follows but that were not delivered, as after they were deleted from etcd,
-- and rebuilds the bundle from the delivered values that it trusts. Returns
-- whether the workload's reload is due.
deliver :: String -> Inventory.Service -> Delivery -> Bool -> IO Bool
deliver name service delivery fresh = do
  checkDelivery name service delivery
  before <- ensure name service
  let directory = home name service
      delivered = Map.fromList [((valueOwner v, valueName v), v) | v <- deliveryValues delivery]
      unread = Set.fromList (deliveryUnread delivery)
      unreadDirectories = Set.map (T.unpack . serviceIdText) unread
  present <- presentValues directory
  -- The files and certificates of values that the agent could not read stay
  -- as they are.
  let kept = Map.filterWithKey (\(owner, _) _ -> Set.member owner unreadDirectories) present
      wanted =
        Map.union
          (Map.fromList [(valueFile key, file v) | (key, v) <- Map.toList delivered, Set.member key (follows service)])
          (Map.restrictKeys kept (Set.map valueFile (follows service)))
      changes = [(path, Just contents) | (path, contents) <- Map.toList wanted, Map.lookup path present /= Just contents]
      removals = [(path, Nothing) | path <- Map.keys present, Map.notMember path wanted]
  -- What is relied on of the service's values, as far as it is known; while
  -- it is not, nothing is.
  let relied =
        Map.fromList
          [ (T.unpack value <.> "json", BL.toStrict (encode (Set.toList (Set.fromList fingerprints))) <> "\n")
          | (value, fingerprints) <- Map.toList (deliveryRelied delivery),
            value `elem` Inventory.shared service
          ]
  existing <- listIfPresent (reliedDirectory directory)
  reliedNow <- traverse (\f -> (f,) <$> readOptionalFile (reliedDirectory directory </> f)) (Set.toList (Set.fromList existing <> Map.keysSet relied))
  let reliedChanges = [f | (f, previous) <- reliedNow, previous /= Map.lookup f relied]
  marked <- mark name service (not (null changes && null removals && null reliedChanges))
  -- Values that are not known to be fresh lose the mark before they come.
  unless fresh $ removeIfExists (freshFile directory)
  forM_ reliedChanges $ \f ->
    maybe (removeIfExists (reliedDirectory directory </> f)) (atomicWriteWithMode 0o600 (reliedDirectory directory </> f)) (Map.lookup f relied)
  forM_ (changes ++ removals) $ \((owner, f), contents) -> do
    let values = valuesDirectory directory </> owner
    case contents of
      Just bytes -> do
        makeDirectory values 0o755 0
        atomicWriteWithMode 0o644 (values </> f) bytes
      Nothing -> removeIfExists (values </> f)
  _ <- removeUnfollowed directory (follows service)
  -- After the values, so that a reader that finds the mark finds them.
  when fresh $ do
    makeDirectory (valuesDirectory directory) 0o755 0
    atomicWriteWithMode 0o644 (freshFile directory) (BL.toStrict (encode (object ["version" .= fileVersion])) <> "\n")
  rebuild name service (received delivery before)
  pure marked
  where
    file v = BL.toStrict (encode (Stored (valueRevision v) (valueContent v))) <> "\n"

checkDelivery :: String -> Inventory.Service -> Delivery -> IO ()
checkDelivery name service delivery =
  unless ((deliveryPrefix delivery, deliveryService delivery) == identity service) $
    fail (name ++ ": the delivered values are for another mesh or service ID")

-- The certificates of each delivered value, and of those on record whose
-- service the agent could not read.
received :: Delivery -> [Trusted] -> [Trusted]
received delivery before = new ++ [t | t <- before, trustedOwner t `elem` deliveryUnread delivery, not (any (same t) new)]
  where
    new = [Trusted (valueOwner v) (valueName v) (map Certificate.pem (Certificate.listed (valueContent v))) | v <- deliveryValues delivery]
    same a b = (trustedOwner a, trustedName a) == (trustedOwner b, trustedName b)

-- Before the workload's values change: whether its reload is due, also one
-- that a crash left due. The marker comes first, so a crash meanwhile still
-- reloads.
mark :: String -> Inventory.Service -> Bool -> IO Bool
mark name service changing
  | Inventory.reload service = do
      when changing $ touch (reloadMarker name)
      doesFileExist (reloadMarker name)
  | otherwise = False <$ removeIfExists (reloadMarker name)

-- Asks systemd to reload the workload once it has started; see
-- idr-mesh-reload@. A restart of that unit while it runs makes it run again,
-- so no change goes unnoticed.
reload :: String -> IO ()
reload name = do
  callChild "systemctl" ["restart", "--no-block", "idr-mesh-reload@" ++ name ++ ".service"]
  removeIfExists (reloadMarker name)

-- Applies the configuration and the system's current certificates to the
-- files of a workload whose directory exists, as after a deployment. Returns
-- whether the workload's reload is due, as for a value it no longer follows.
refresh :: String -> Inventory.Service -> IO Bool
refresh name service = do
  present <- doesDirectoryExist (unitDirectory name)
  if present then prepare name service else pure False

-- The namespace goes down or comes up: no value is fresh for it until the
-- agent delivers values that it read from etcd for the new one.
stale :: String -> IO ()
stale name = do
  identities <- listIfPresent (unitDirectory name)
  forM_ identities $ \each -> removeIfExists (freshFile (unitDirectory name </> each))

-- A workload that left the inventory.
remove :: String -> IO ()
remove name = removePathForcibly (unitDirectory name)

-- Run by root on the host before the workload starts. netd prepares its
-- files, and then this waits until the bundle holds the certificates of every
-- value the workload trusts, for two minutes at most. The workload then starts
-- in any case, and netd adds the missing certificates once the agent delivers
-- them.
prepareWorkload :: NS.Workload -> IO ()
prepareWorkload ns = do
  let name = NS.serviceName ns
  started <- getMonotonicTime
  let elapsed = subtract started <$> getMonotonicTime
      -- netd or systemd may be busy, as during a deployment. Attempts and
      -- retries end before the unit's three minutes do.
      retrying :: String -> (Double -> IO a) -> IO a
      retrying what attempt = do
        result <- trySync (elapsed >>= attempt)
        spent <- elapsed
        case result of
          Left err | spent < 168 -> do
            logLine (name ++ ": could not " ++ what ++ " yet: " ++ describe err)
            threadDelay 2000000 >> retrying what attempt
          _ -> either throwIO pure result
      retried what r = retrying what (\before -> requestWithin (max 1 (min 60 (floor (172 - before)))) r)
      -- A deployment may change what the workload trusts meanwhile.
      configured = do
        inventory <- Inventory.readInventory
        maybe (fail (name ++ " is not in the mesh inventory")) pure (Map.lookup name (Inventory.services inventory))
      wait = do
        absent <- configured >>= missing name
        spent <- elapsed
        if null absent || spent >= 120
          then pure absent
          else threadDelay 500000 >> wait
  retried "prepare the shared files" (Prepare ns)
  absent <- wait
  -- Only a start, not a deployment that runs this for a running workload,
  -- loads the certificates anew.
  starting <- retrying "ask systemd whether the workload starts" (const (startJob (name ++ ".service")))
  when starting $ retried "report the start" (Started ns)
  unless (null absent) . logLine $
    name
      ++ ": starting before the agent delivered the trusted certificates of "
      ++ unwords [T.unpack (serviceIdText owner) ++ "/" ++ T.unpack value | (owner, value) <- absent]

-- The trusted values whose certificates the bundle lacks.
missing :: String -> Inventory.Service -> IO [(ServiceId, Text)]
missing name service = do
  record <- readSaved recordVersion (recordFile name)
  let delivered = case record of
        Just r | (recordPrefix r, recordService r) == identity service -> Set.fromList [(trustedOwner t, trustedName t) | t <- recordTrusted r]
        _ -> Set.empty
  pure (Set.toList (trusts service `Set.difference` delivered))

-- The workload's directories, for its current mesh and service ID only.
-- Returns the trusted certificates on record for that ID.
ensure :: String -> Inventory.Service -> IO [Trusted]
ensure name service = do
  group <- groupID <$> getGroupEntryForName "idr-mesh"
  let directory = home name service
  makeDirectory (unitDirectory name) 0o750 group
  entries <- listIfPresent (unitDirectory name)
  forM_ entries $ \entry ->
    unless (entry == takeFileName directory) $
      removePathForcibly (unitDirectory name </> entry)
  makeDirectory directory 0o750 group
  makeDirectory (valuesDirectory directory) 0o755 0
  makeDirectory (certsDirectory directory) 0o755 0
  makeDirectory (trustDirectory directory) 0o755 0
  makeDirectory (proposalsDirectory directory) 0o770 group
  makeDirectory (reliedDirectory directory) 0o700 0
  makeDirectory (peersDirectory directory) 0o755 0
  makeDirectory (hostDirectory directory) 0o755 0
  makeDirectory (leasesDirectory directory) 0o755 0
  recorded name service

-- The trusted certificates on record for the workload's current mesh and
-- service ID. An error reading the record fails, rather than drop what it
-- holds.
recorded :: String -> Inventory.Service -> IO [Trusted]
recorded name service = do
  record <- readState recordVersion (recordFile name)
  pure $ case record of
    Just r | (recordPrefix r, recordService r) == identity service -> recordTrusted r
    _ -> []

-- Keeps the trusted values that the workload still trusts, and rebuilds its
-- bundle from them.
rebuild :: String -> Inventory.Service -> [Trusted] -> IO ()
rebuild name service trusted = do
  let kept = granted service trusted
      certs = certsDirectory (home name service)
  system <- systemCertificates
  replace 0o644 (certs </> "ca-certificates.crt") (bundle system kept)
  pointTo (certs </> "ca-bundle.crt") "ca-certificates.crt"
  -- Each value's certificates alone too, for a program that trusts one peer
  -- for a connection rather than all of the bundle.
  let alone = trustDirectory (home name service)
      owners = nub (map trustedOwner kept)
      ownerDirectory owner = alone </> T.unpack (serviceIdText owner)
  present <- listIfPresent alone
  forM_ present $ \entry -> unless (entry == spiffeFile || entry `elem` map (T.unpack . serviceIdText) owners) (removePathForcibly (alone </> entry))
  forM_ owners $ \owner -> do
    let files = [(valuePem t, certificatesOf t) | t <- kept, trustedOwner t == owner]
    makeDirectory (ownerDirectory owner) 0o755 0
    before <- listIfPresent (ownerDirectory owner)
    forM_ before $ \entry -> unless (entry `elem` map fst files) (removePathForcibly (ownerDirectory owner </> entry))
    forM_ files $ \(file, contents) -> replace 0o644 (ownerDirectory owner </> file) contents
  replace 0o644 (alone </> spiffeFile) (spiffeBundle kept)
  -- Last, as the start waits for the record: the bundle is then in place.
  writeRecord name service kept

granted :: Inventory.Service -> [Trusted] -> [Trusted]
granted service = filter (trustedBy service)

systemCertificates :: IO ByteString
systemCertificates = fromMaybe BS.empty <$> optionalFile (readRegularFile systemBundle)

bundle :: ByteString -> [Trusted] -> ByteString
bundle system trusted = separated <> foldMap certificatesOf trusted
  where
    separated = if BS.null system || BC.last system == '\n' then system else system <> "\n"

valuePem :: Trusted -> FilePath
valuePem t = T.unpack (trustedName t) <.> "pem"

certificatesOf :: Trusted -> ByteString
certificatesOf = foldMap T.encodeUtf8 . trustedCertificates

-- The mesh signer publishes its authority as `ca`. Other values can
-- contain certificates for uses such as HTTPS to an external service.
spiffeBundle :: [Trusted] -> ByteString
spiffeBundle trusted = BL.toStrict (encode (bundleMap [(trustedOwner t, trustedCertificates t) | t <- trusted, trustedName t == "ca"]))

-- For a runtime that gives them to its own containers, the files that an
-- ordinary workload sees as /etc/ssl/certs and /run/idr-mesh/trust.
trustFiles :: [Trusted] -> IO (Map FilePath ByteString)
trustFiles trusted = do
  system <- systemCertificates
  pure . Map.fromList $
    ("certs/ca-certificates.crt", bundle system trusted)
      : ("trust" </> spiffeFile, spiffeBundle trusted)
      : [("trust" </> T.unpack (serviceIdText (trustedOwner t)) </> valuePem t, certificatesOf t) | t <- trusted]

-- By "<owner>/<name>" of each value, the SHA-256 fingerprints of its
-- certificates.
certificateNames :: [Trusted] -> Map Text [Text]
certificateNames trusted =
  Map.fromList
    [ (serviceIdText (trustedOwner t) <> "/" <> trustedName t, [Certificate.fingerprintText (Certificate.fingerprint c) | Right c <- map Certificate.parsePem (trustedCertificates t)])
    | t <- trusted
    ]

spiffeFile :: FilePath
spiffeFile = "spiffe.json"

-- A SPIFFE bundle map, as gRPC (gRFC A87) and Envoy read it: for each trust
-- domain, <service id>.mesh, its authorities' certificates as keys of the
-- use x509-svid. Each certificate is listed by its DER, with the kind of its
-- key. Only RSA and EC keys are listed, and only domains with keys: a reader
-- refuses the whole map for a key of another kind or a domain without keys.
bundleMap :: [(ServiceId, [Text])] -> Value
bundleMap domains =
  object
    [ "trust_domains"
        .= object [Key.fromText (serviceIdText owner <> ".mesh") .= object ["keys" .= keys] | (owner, certificates) <- domains, let keys = mapMaybe key certificates, not (null keys)]
    ]
  where
    key raw = do
      -- Through idr's own reading first, which takes exactly one certificate.
      certificate <- either (const Nothing) Just (Certificate.parsePem raw)
      let body = T.concat (filter (not . T.isPrefixOf "-----") (map T.strip (T.lines (Certificate.pem certificate))))
      der <- either (const Nothing) Just (B64.decode (T.encodeUtf8 body))
      kind <- case X509.certPubKey . X509.getCertificate <$> X509.decodeSignedCertificate der of
        Right (X509.PubKeyRSA _) -> Just ("RSA" :: Text)
        Right (X509.PubKeyEC _) -> Just "EC"
        _ -> Nothing
      pure (object ["kty" .= kind, "use" .= ("x509-svid" :: Text), "x5c" .= [body]])

-- Only a workload with trusted values has a record.
writeRecord :: String -> Inventory.Service -> [Trusted] -> IO ()
writeRecord name service trusted
  | null trusted = removeIfExists (recordFile name)
  | otherwise = do
      let (prefix, own) = identity service
      replace 0o600 (recordFile name) (encodeState recordVersion (Record prefix own trusted))

-- The value files, by service directory and file name, with their contents.
presentValues :: FilePath -> IO (Map (FilePath, FilePath) ByteString)
presentValues directory = do
  let values = valuesDirectory directory
  owners <- ownersIn values
  fmap (Map.fromList . concat)
    . traverse
      ( \owner -> do
          files <- listIfPresent (values </> owner)
          traverse (\f -> ((owner, f),) . fromMaybe BS.empty <$> readOptionalFile (values </> owner </> f)) files
      )
    $ owners

-- The directories of the values of each service, without the mark of their
-- freshness, which starts with a dot.
ownersIn :: FilePath -> IO [FilePath]
ownersIn values = filter (not . ("." `isPrefixOf`)) <$> listIfPresent values

valueFile :: (ServiceId, Text) -> (FilePath, FilePath)
valueFile (owner, value) = (T.unpack (serviceIdText owner), T.unpack value <.> "json")

-- Removes the files of values that the workload does not follow, and empty
-- service directories. Returns whether it removed a file.
removeUnfollowed :: FilePath -> Set (ServiceId, Text) -> IO Bool
removeUnfollowed directory followed = do
  let values = valuesDirectory directory
      wanted = Set.map valueFile followed
  owners <- ownersIn values
  fmap or . forM owners $ \owner -> do
    files <- listIfPresent (values </> owner)
    let unwanted = filter (\f -> Set.notMember (owner, f) wanted) files
    mapM_ (removePathForcibly . ((values </> owner) </>)) unwanted
    remaining <- listIfPresent (values </> owner)
    when (null remaining) $ removePathForcibly (values </> owner)
    pure (not (null unwanted))

-- A directory that only root writes in, unless its group may.
makeDirectory :: FilePath -> FileMode -> GroupID -> IO ()
makeDirectory path mode group = do
  existing <- optionalFile (getSymbolicLinkStatus path)
  case existing of
    Just status | isDirectory status -> pure ()
    Just _ -> removeIfExists path >> createDirectory path
    Nothing -> createDirectory path
  setOwnerAndGroup path 0 group
  setFileMode path mode

-- Replaces whatever is at the path with a link to the target, by a rename.
pointTo :: FilePath -> FilePath -> IO ()
pointTo path target = do
  existing <- optionalFile (getSymbolicLinkStatus path)
  current <- case existing of
    Just status | isSymbolicLink status -> Just <$> readSymbolicLink path
    Just status | isDirectory status -> Nothing <$ removePathForcibly path
    _ -> pure Nothing
  unless (current == Just target) $ do
    let fresh = path <.> "new"
    removeIfExists fresh
    createSymbolicLink target fresh
    rename fresh path

-- Writes the file only when its contents change.
replace :: FileMode -> FilePath -> ByteString -> IO ()
replace mode path contents = do
  previous <- readOptionalFile path
  unless (previous == Just contents) $ atomicWriteWithMode mode path contents

-- Whether systemd starts the unit's processes anew once this is done: a
-- restart or a start of the unit waits for it. A start of a running unit, or
-- one already starting, which still runs this, changes nothing.
startJob :: String -> IO Bool
startJob unit = do
  let query args = do
        (status, output) <- readProcessBytes CloseStderr "systemctl" args
        unless (status == ExitSuccess) . fail $ "systemctl " ++ unwords args ++ " failed: " ++ show status
        pure output
  jobs <- query ["list-jobs", "--no-legend", "--plain", unit]
  state <- query ["show", "--property=ActiveState", "--value", unit]
  let waiting = [kind | [_, _, kind, "waiting"] <- map BC.words (BC.lines jobs)]
  -- A state that systemd did not tell counts as running.
  pure ("restart" `elem` waiting || ("start" `elem` waiting && BC.strip state `elem` ["inactive", "failed", "activating", "deactivating"]))

-- By "<owner>/<name>" of each trusted value, the SHA-256 fingerprints of its
-- certificates in the bundle; none for one the bundle lacks.
trustedFingerprints :: String -> Inventory.Service -> IO (Map Text [Text])
trustedFingerprints name service = do
  record <- readSaved recordVersion (recordFile name)
  let configured = Map.fromList [(serviceIdText owner <> "/" <> value, []) | (owner, value) <- Set.toList (trusts service)]
  pure . (`Map.union` configured) . certificateNames $
    granted service [t | Just r <- [record], (recordPrefix r, recordService r) == identity service, t <- recordTrusted r]

-- The file of a declared peer's instances, and of the host's public addresses.
peerFile :: ServiceId -> FilePath
peerFile peer = T.unpack (serviceIdText peer) <.> "json"

hostsFile :: ServiceId -> FilePath
hostsFile peer = T.unpack (serviceIdText peer) <.> "hosts"

-- The further labels of the workload's own instances, by instance name,
-- and the names to keep in DNS even when the member is absent.
type Aliases = Map InstanceName [InstanceName]

type Labels = (Aliases, Set InstanceName)

labels :: String -> Inventory.Service -> IO Labels
labels name service =
  (,) <$> aliases name service <*> case Inventory.dnsFallback service of
    Nothing -> pure Set.empty
    Just (value, field) -> fromMaybe Set.empty <$> sharedField name service value (Key.fromText field)

sharedField :: (FromJSON a) => String -> Inventory.Service -> Text -> Key -> IO (Maybe a)
sharedField name service value field = do
  let (owner, file) = valueFile (Inventory.id service, value)
  bytes <- readOptionalFile (valuesDirectory (home name service) </> owner </> file)
  pure $ do
    Stored _ content <- bytes >>= decodeStrict'
    parseMaybe (withObject "labelled shared value" (.: field)) content

aliases :: String -> Inventory.Service -> IO Aliases
aliases name service = case Inventory.aliases service of
  Nothing -> pure Map.empty
  Just value -> do
    listed <- fromMaybe Map.empty <$> sharedField name service value "aliases"
    pure (Map.fromListWith (++) [(target, [label]) | (given, String to) <- Map.toList listed, Just label <- [named given], Just target <- [named to]])
  where
    named :: Text -> Maybe InstanceName
    named = parseMaybe parseJSON . String

-- Real names win over aliases, and both win over fallback records.
-- Linux rejects TCP connections to multicast addresses before routing.
further :: Labels -> [(Text, InstanceName)] -> [(Text, InstanceName)]
further (known, fallback) members = named ++ [("ff00::", label) | label <- Set.toList fallback, Set.notMember label taken, Set.notMember label claimed]
  where
    taken = Set.fromList (map snd members)
    named = [(at, label) | (at, n) <- members, label <- Map.findWithDefault [] n known, Set.notMember label taken]
    claimed = Set.fromList (map snd named)

-- Consumers of hosts(5) can need to reach other members
-- before they are ready. An instance can always reach itself on loopback.
writeHosts :: FilePath -> Inventory.Service -> Aliases -> ServiceId -> [(Text, InstanceName)] -> IO ()
writeHosts directory service known peer remote = do
  let own = peer == Inventory.id service
      members = [("::1", n) | own, Just n <- [Inventory.instanceName service]] ++ remote
      line (address, label) = address <> " " <> instanceNameText label <> "\n"
  replace 0o644 (directory </> hostsFile peer) (T.encodeUtf8 (foldMap line (members ++ if own then further (known, Set.empty) members else [])))

ownTable :: Inventory.Service -> [ServiceId]
ownTable service = [Inventory.id service | Just _ <- [Inventory.instanceName service]]

writeHost :: FilePath -> [Text] -> IO ()
writeHost directory public =
  replace 0o644 (hostDirectory directory </> "addresses.json") (BL.toStrict (encode (object ["version" .= fileVersion, "publicAddresses" .= public])))

-- Before the workload starts, which can be before netd applies it: the
-- host's public addresses as the agent last saw them, no instances for each
-- declared peer that netd has not described yet, and no lease held of those
-- the agent has not reported on yet. Files of leases no longer declared go.
describeAtStart :: String -> Inventory.Service -> IO ()
describeAtStart name configured = do
  service <- Inventory.resolveName name configured
  let directory = home name service
      leaseFile lease = T.unpack lease <.> "json"
  host <- readSaved Addresses.addressesVersion Addresses.addressesFile
  writeHost directory (maybe [] Addresses.advertised host)
  forM_ (Set.toList (Inventory.peers service)) $ \peer -> do
    let path = peersDirectory directory </> peerFile peer
    present <- doesFileExist path
    unless present $ replace 0o644 path (BL.toStrict (encode (object ["version" .= fileVersion, "instances" .= ([] :: [Value]), "members" .= ([] :: [Value])])))
  let local = hostDirectory directory </> "instance.json"
  case Inventory.instanceName service of
    Just label -> replace 0o644 local (encodeState 1 label)
    Nothing -> removeIfExists local
  forM_ (ownTable service) $ \peer -> do
    let peers = peersDirectory directory
    present <- doesFileExist (peers </> hostsFile peer)
    unless present $ aliases name service >>= \known -> writeHosts peers service known peer []
  forM_ (Inventory.leases service) $ \lease -> do
    let path = leasesDirectory directory </> leaseFile lease
    present <- doesFileExist path
    unless present $ replace 0o644 path (BL.toStrict (encode (object ["version" .= fileVersion, "held" .= False, "until" .= (0 :: Int)])))
  entries <- listIfPresent (leasesDirectory directory)
  forM_ entries $ \entry ->
    unless (entry `elem` map leaseFile (Inventory.leases service)) $ removeIfExists (leasesDirectory directory </> entry)

-- Writes where the workload reads them the instances of each peer service it
-- declares, with their weights, and the host's public addresses. An instance
-- at an address in `absent` keeps the readiness that it reported last, and
-- is marked as not registered. Files of peers it no longer declares go.
describePeers :: String -> Inventory.Service -> Apply.Outcome -> Apply.Serving -> [Text] -> IO ()
describePeers name configured Apply.Outcome {Apply.installed, Apply.weights, Apply.readiness, Apply.absent} serving public = do
  service <- Inventory.resolveName name configured
  let directory = home name service
      peers = peersDirectory directory
      -- Peers in other clusters, reached over links, are installed but not
      -- in the inventory's peers.
      declared = Set.toList (Set.union (Inventory.peers service) (Set.fromList [owner | (owner, _, _) <- installed]))
      tables = Set.toList (Set.fromList (ownTable service ++ [owner | (owner, _, Just _) <- installed]))
      peerEntries peer =
        [ (address, ["address" .= address, "weight" .= Map.findWithDefault 1 address weights] ++ ["name" .= n | Just n <- [label]] ++ ["registered" .= False | Set.member address absent], Map.findWithDefault R.ready address readiness)
        | (owner, address, label) <- installed,
          owner == peer
        ]
  -- An apply can come before the workload's first preparation, and one
  -- prepared by an older netd lacks the newer subdirectories.
  prepared <- doesDirectoryExist directory
  unless prepared $ void (ensure name service)
  makeDirectory peers 0o755 0
  makeDirectory (hostDirectory directory) 0o755 0
  forM_ declared $ \peer -> do
    let listed = peerEntries peer
        ready = Map.findWithDefault Map.empty peer serving
        instances = [object entry | (address, entry, _) <- listed, Map.member address ready]
        members = [object (entry ++ ["state" .= R.state h, "checks" .= R.checks h]) | (_, entry, h) <- listed]
    replace 0o644 (peers </> peerFile peer) (BL.toStrict (encode (object ["version" .= fileVersion, "instances" .= instances, "members" .= members])))
  known <- aliases name service
  forM_ tables $ \peer ->
    writeHosts peers service known peer [(address, label) | (owner, address, Just label) <- installed, owner == peer]
  let keep = map peerFile declared ++ map hostsFile tables
  entries <- listIfPresent peers
  forM_ entries $ \entry ->
    unless (entry `elem` keep) $ removeIfExists (peers </> entry)
  writeHost directory public

-- Writes whether the workload holds each of its service's leases, and until
-- when. A lease the agent did not mention is not held; files of leases the
-- service no longer has go. A report for the workload's previous mesh or
-- service ID, which a deployment changed, is refused.
describeLeases :: String -> Inventory.Service -> (MeshPrefix, ServiceId) -> [Netd.Lease] -> IO ()
describeLeases name service reporter reported = do
  unless (reporter == identity service) $
    fail (name ++ ": the lease report is for another mesh or service ID")
  let directory = home name service
      leases = leasesDirectory directory
      file lease = T.unpack lease <.> "json"
      stateOf lease = case [l | l <- reported, Netd.leaseName l == lease] of
        l : _ -> (Netd.leaseHeld l, Netd.leaseUntil l)
        [] -> (False, 0)
  prepared <- doesDirectoryExist directory
  unless prepared $ void (ensure name service)
  makeDirectory leases 0o755 0
  forM_ (Inventory.leases service) $ \lease -> do
    let (held, expiry) = stateOf lease
    replace 0o644 (leases </> file lease) (BL.toStrict (encode (object ["version" .= fileVersion, "held" .= held, "until" .= expiry])))
  entries <- listIfPresent leases
  forM_ entries $ \entry ->
    unless (entry `elem` map file (Inventory.leases service)) $ removeIfExists (leases </> entry)
