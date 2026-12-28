-- The declared buckets, policies and users, kept as declared by the member
-- that holds the lease. The shared value `rustfs-applied` remembers what the
-- members created, each with a mark of how it was declared: a pass touches
-- only what is missing or declared otherwise since, and removes only users
-- and policies of that record or access keys expressly reserved for a
-- rotating client. Buckets stay.
module IDR.RustFS.Access
  ( Settings (..),
    Outcome (..),
    apply,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (foldM, forM, forM_, unless, when)
import Crypto.Hash (Digest, MD5, hash)
import Crypto.Hash.Algorithms (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteArray (convert)
import Data.ByteArray.Encoding (Base (Base16, Base64), convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (lefts)
import Data.List (intercalate, nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Scientific (floatingOrInteger)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Vector qualified as V
import IDR.Common.File (Durability (Durable), handOff, private, privateFile, readOptionalFile, write)
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (Proposal (..), Revision, Stored (..))
import IDR.RustFS.Http
import System.FilePath (takeDirectory, (</>))

data Settings = Settings
  { api :: Api,
    -- Logs what a pass can repeat for long.
    say :: String -> IO (),
    -- Where this member takes requests.
    authority :: Text,
    -- The declaration, and the users' secret keys by access key.
    file :: FilePath,
    keys :: FilePath,
    -- A mesh workload proposes a shared record. Otherwise the sole
    -- writer keeps it beside the first drive.
    directory :: FilePath,
    owner :: Maybe Text,
    rootKey :: ByteString
  }

-- A bucket as declared. `versioning` and `quota` stay as they are when not
-- given; `policy` and each configuration are set when given.
data Bucket = Bucket
  { objectLock :: Bool,
    versioning :: Maybe Bool,
    quota :: Maybe Integer,
    policy :: Maybe Value,
    -- S3's configurations of a bucket by their subresource, such as
    -- `lifecycle`, each as the elements of its XML.
    configuration :: Map Text Value
  }

instance FromJSON Bucket where
  parseJSON = withObject "bucket" $ \o ->
    Bucket <$> o .:? "objectLock" .!= False <*> o .:? "versioning" <*> o .:? "quota" <*> o .:? "policy" <*> o .:? "configuration" .!= Map.empty

newtype User = User {attached :: [Text]}

instance FromJSON User where
  parseJSON = withObject "user" $ \o -> User <$> o .:? "policies" .!= []

data Retiring = Retiring {user :: Text, nextUser :: Text, expires :: Integer, credential :: FilePath}

instance FromJSON Retiring where
  parseJSON = withObject "retiring key" $ \o -> Retiring <$> o .: "user" <*> o .: "nextUser" <*> o .: "expires" <*> o .: "credential"

-- `roots`: the root element of each configuration that S3 takes as XML, by
-- its subresource.
data Declared = Declared {buckets :: Map Text Value, policies :: Map Text Value, users :: Map Text Value, roots :: Map Text Text, retiring :: Map Text Retiring}

instance FromJSON Declared where
  parseJSON = withObject "declared access" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "declared access of another version"
    Declared <$> o .:? "buckets" .!= Map.empty <*> o .:? "policies" .!= Map.empty <*> o .:? "users" .!= Map.empty <*> o .: "configurations" <*> o .:? "retiring" .!= Map.empty

-- What the members created, each with the mark of its declaration, and the
-- mark of the whole declaration once the cluster is as it says.
data Applied = Applied {digest :: Text, buckets :: Map Text Text, policies :: Map Text Text, users :: Map Text Text}
  deriving (Eq)

instance FromJSON Applied where
  parseJSON = withObject "applied access" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "applied access of another version"
    Applied <$> o .: "digest" <*> o .: "buckets" <*> o .: "policies" <*> o .: "users"

instance ToJSON Applied where
  toJSON a = object ["version" .= (1 :: Int), "digest" .= a.digest, "buckets" .= a.buckets, "policies" .= a.policies, "users" .= a.users]

data Outcome = Outcome
  { -- Whether the cluster is as declared after the pass.
    current :: Bool,
    -- Declared things that are not as declared, and removed ones that stay.
    refused :: Int
  }

-- A mark that only tells whether a declaration changed: nobody without the
-- root user's key learns a user's key from it.
mark :: ByteString -> [ByteString] -> Text
mark key parts = TE.decodeUtf8 (convertToBase Base16 (convert (hmacGetDigest (hmac key (BS.intercalate "\0" parts) :: HMAC SHA256)) :: ByteString))

-- One element of S3's XML for a JSON value: an object's fields are its
-- children, and a list repeats the element.
xml :: Text -> Value -> Text
xml name = \case
  Array items -> T.concat (map (xml name) (V.toList items))
  Object fields -> element (T.concat [xml (Key.toText k) v | (k, v) <- KM.toList fields])
  String text -> element (escape text)
  Number n -> element (either (T.pack . show) (T.pack . show) (floatingOrInteger n :: Either Double Integer))
  Bool b -> element (if b then "true" else "false")
  Null -> ""
  where
    element inner = "<" <> name <> ">" <> inner <> "</" <> name <> ">"

escape :: Text -> Text
escape = T.replace "'" "&apos;" . T.replace "\"" "&quot;" . T.replace "<" "&lt;" . T.replace ">" "&gt;" . T.replace "&" "&amp;"

-- The bucket names of S3's list.
names :: BL.ByteString -> [Text]
names listing = [T.takeWhile (/= '<') rest | rest <- drop 1 (T.splitOn "<Name>" (TE.decodeUtf8 (BL.toStrict listing)))]

-- Something declared: its mark, whether the cluster has it, and how to make
-- it as declared.
data Item = Item {name :: Text, wanted :: Text, present :: Bool, requires :: [Text], make :: IO (Either String ())}

-- A blank mark keeps ownership without claiming that the resource is as
-- declared. Also blank the marks of removals, in case a rollback needs to
-- restore something that was already deleted.
prepare :: Map Text Text -> [Item] -> Map Text Text
prepare before items = Map.union (Map.fromList [(item.name, known item) | item <- items]) ("" <$ before)
  where
    known item
      | item.present && Map.lookup item.name before == Just item.wanted = item.wanted
      | otherwise = ""

data Journal = Local | Shared (Maybe Revision)

-- Record the intent durably before changing permissions. On the mesh
-- only a committed proposal proves that the next writer will see it.
publish :: Settings -> FilePath -> Journal -> Applied -> IO (Maybe Journal)
publish _ stored Local desired = do
  target <- privateFile stored
  write Durable (Just 0o600) target (BL.toStrict (encode desired))
  pure (Just Local)
publish s stored (Shared revision) desired = do
  let value = toJSON desired
      wait tries = do
        bytes <- readOptionalFile stored
        case bytes >>= decodeStrict' of
          Just (Stored rev found) | Just rev /= revision -> pure (if found == value then Just (Shared (Just rev)) else Nothing)
          _ | tries > 0 -> threadDelay 200000 >> wait (tries - 1)
          _ -> pure Nothing
  stage <- private "/var/lib/idr-mesh/drafts"
  ok <- s.api.mayWrite
  if ok
    then do
      handOff stage 0o644 (s.directory </> "proposals" </> "rustfs-applied.json") (BL.toStrict (encode (Proposal revision value)))
      wait (15 :: Int)
    else pure Nothing

-- `thorough` also looks for declared things that are missing while the
-- declaration is the one that was applied. Returns nothing when this member
-- may not change the cluster, or could not ask it.
apply :: Settings -> Bool -> IO (Maybe Outcome)
apply s thorough = do
  raw <- BS.readFile s.file
  secrets <- BS.readFile s.keys
  declared <- either (fail . ((s.file <> ": ") <>)) pure (eitherDecodeStrict' raw) :: IO Declared
  secretOf <- either (fail . ("the users' keys: " <>)) pure (eitherDecodeStrict' secrets) :: IO (Map Text Text)
  now <- floor <$> getPOSIXTime
  let expired = Map.filter (\r -> r.expires <= now) declared.retiring
      wantedUsers = Map.difference declared.users expired
      parent = maybe s.directory (\owner -> s.directory </> "values" </> T.unpack owner) s.owner
      stored = parent </> "rustfs-applied.json"
      entire = mark s.rootKey (raw : secrets : map TE.encodeUtf8 (Map.keys expired))
  saved <- readOptionalFile stored
  (journal, applied) <- case (s.owner, saved) of
    (_, Nothing) -> pure (maybe Local (const (Shared Nothing)) s.owner, Applied "" Map.empty Map.empty Map.empty)
    (Nothing, Just bytes) -> (Local,) <$> either (fail . ((stored <> ": ") <>)) pure (eitherDecodeStrict' bytes)
    (Just _, Just bytes) -> do
      found <- either (fail . ((stored <> ": ") <>)) pure (eitherDecodeStrict' bytes) :: IO Stored
      known <- either (fail . ((stored <> ": ") <>)) pure (parseEither parseJSON found.value)
      pure (Shared (Just found.revision), known)
  ask <- if applied.digest == entire && not thorough then pure False else s.api.mayWrite
  if applied.digest == entire && not thorough
    then pure (Just (Outcome True 0))
    else
      if not ask
        then pure Nothing
        else do
          havePolicies <- listed "/rustfs/admin/v3/list-canned-policies"
          haveUsers <- listed "/rustfs/admin/v3/list-users"
          bucketList <- request s.api 30 "GET" s.authority "/" [] ""
          case (havePolicies, haveUsers, bucketList) of
            (Right policies, Right users, Right listing) | listing.status == 200 -> do
              let haveBuckets = names listing.body
              bucketItems <- forM (Map.toList declared.buckets) $ \(name, v) -> do
                b <- either (fail . (("bucket " <> T.unpack name <> ": ") <>)) pure (parseEither parseJSON v) :: IO Bucket
                pure (Item name (mark s.rootKey [BL.toStrict (encode v)]) (name `elem` haveBuckets) [] (bucket declared.roots (name `elem` haveBuckets) name b))
              userItems <- forM (Map.toList wantedUsers) $ \(name, v) -> do
                u <- either (fail . (("user " <> T.unpack name <> ": ") <>)) pure (parseEither parseJSON v) :: IO User
                let retiring = Map.lookup name declared.retiring
                secret <- case retiring of
                  Nothing -> pure (Map.lookup name secretOf)
                  Just r -> do
                    -- previousOf returns the current bytes outside the
                    -- overlap. Never install them under a second login.
                    prior <- TE.decodeUtf8 <$> BS.readFile (takeDirectory s.keys </> r.credential)
                    pure $ if Just prior `elem` [Map.lookup r.user secretOf, Map.lookup r.nextUser secretOf] then Nothing else Just prior
                pure (Item name (mark s.rootKey [BL.toStrict (encode v), maybe "" TE.encodeUtf8 secret]) (Map.member name users) u.attached (user name u secret retiring))
              let policyItems = [Item name (mark s.rootKey [BL.toStrict (encode document)]) (Map.member name policies) [] (policy name document) | (name, document) <- Map.toList declared.policies]
                  -- A missing shared inventory must not resurrect a reserved
                  -- login. RustFS may also omit a live user from its IAM cache.
                  cleanup = if applied.digest == entire then Map.intersection expired users else expired
                  owned = Map.union applied.users ("" <$ cleanup)
                  pending = Applied "" (prepare applied.buckets bucketItems) (prepare applied.policies policyItems) (prepare owned userItems)
                  -- A pass can lose the lease or stop between any two
                  -- requests, even between creating a key and attaching its
                  -- policies. Record the whole change before the first one.
                  run base rev = do
                    policies' <- update "policy" pending.policies Map.empty policyItems
                    buckets' <- update "bucket" pending.buckets Map.empty bucketItems
                    users' <- update "user" pending.users policies' userItems
                    -- Users before the policies attached to them.
                    users'' <- remove "user" removeUser pending.users users'
                    policies'' <- remove "policy" removePolicy pending.policies policies'
                    let failed = sum (map (Map.size . Map.filter T.null) [buckets', policies'', users''])
                        next = Applied (if failed == 0 then entire else "") buckets' policies'' users''
                        result = Outcome (failed == 0) failed
                    if next == base then pure (Just result) else fmap (result <$) (publish s stored rev next)
              if pending == applied {digest = ""}
                then run applied journal
                else publish s stored journal pending >>= maybe (pure Nothing) (run pending)
            _ -> do
              let reason = either id (\(_, _, listing) -> refusal listing) ((,,) <$> havePolicies <*> haveUsers <*> bucketList)
              Nothing <$ s.say ("This member does not list the cluster's policies, users and buckets: " <> reason)
  where
    listed :: ByteString -> IO (Either String (Map Text Value))
    listed path = requestJson s.api 30 "GET" s.authority path [] Nothing
    update :: String -> Map Text Text -> Map Text Text -> [Item] -> IO (Map Text Text)
    update what pending policies items = Map.fromList <$> mapM one items
      where
        one item
          | Map.lookup item.name pending == Just item.wanted = pure (item.name, item.wanted)
          -- A rejected policy change can leave a broader document under
          -- the same name. Do not grant it to a new key.
          | any (\name -> Map.lookup name policies == Just "") item.requires = refused item "a required policy was not applied"
          | otherwise =
              item.make >>= \case
                Right () -> pure (item.name, item.wanted)
                Left err -> refused item err
        refused item err = (item.name, "") <$ s.say ("The " <> what <> " " <> T.unpack item.name <> " is not as declared: " <> err)
    remove what delete before wanted = foldM step wanted (Map.keys (Map.difference before wanted))
      where
        step kept name =
          delete name >>= \case
            Right () -> kept <$ logLine ("Removed the " <> what <> " " <> T.unpack name <> ", which is no longer declared")
            Left err -> Map.insert name "" kept <$ s.say ("The " <> what <> " " <> T.unpack name <> " stays: " <> err)
    send method = requestWith s.api 60 method s.authority
    success a
      | a.status >= 200 && a.status < 300 = Right ()
      | otherwise = Left (refusal a)
    change method path query payload further = (>>= success) <$> send method path query payload further
    put path query payload = change "PUT" path query payload []
    -- S3 asks for the body's MD5 with some configurations.
    configure path key payload = change "PUT" path [(key, "")] payload [("content-md5", convertToBase Base64 (convert (hash payload :: Digest MD5) :: ByteString))]
    policy name document = put "/rustfs/admin/v3/add-canned-policy" [("name", TE.encodeUtf8 name)] (BL.toStrict (encode document))
    removePolicy name = change "DELETE" "/rustfs/admin/v3/remove-canned-policy" [("name", TE.encodeUtf8 name)] "" []
    -- Both list-users and remove-user consult the member's IAM cache.
    -- On a miss, disabling reads the identity from storage and refreshes
    -- that cache. Only its specific missing-user error proves absence.
    removeUser name = do
      let key = [("accessKey", TE.encodeUtf8 name)]
          delete = send "DELETE" "/rustfs/admin/v3/remove-user" key "" []
          missing = TE.encodeUtf8 (xml "Message" (String ("failed to set user status: user '" <> name <> "' does not exist")))
      delete >>= \case
        Right a
          | a.status == 404 ->
              send "PUT" "/rustfs/admin/v3/set-user-status" (("status", "disabled") : key) "" [] >>= \case
                Right b | b.status == 500 && missing `BS.isInfixOf` BL.toStrict b.body -> pure (Right ())
                Right b | Right () <- success b -> (>>= success) <$> delete
                other -> pure (other >>= success)
        other -> pure (other >>= success)
    user :: Text -> User -> Maybe Text -> Maybe Retiring -> IO (Either String ())
    user name u secretKey retiring = do
      -- Bucket reconciliation can take longer than the remaining overlap.
      forM_ retiring $ \r -> do
        now <- floor <$> getPOSIXTime
        when (r.expires <= now) (fail "the previous access key expired during reconciliation")
      case secretKey of
        Nothing -> pure (Left "its secret key is missing")
        Just secret -> do
          added <- put "/rustfs/admin/v3/add-user" [("accessKey", TE.encodeUtf8 name)] (BL.toStrict (encode (object ["secretKey" .= secret, "status" .= ("enabled" :: Text)])))
          case added of
            Left err -> pure (Left err)
            Right () -> put "/rustfs/admin/v3/set-user-or-group-policy" [("policyName", TE.encodeUtf8 (T.intercalate "," u.attached)), ("userOrGroup", TE.encodeUtf8 name), ("isGroup", "false")] ""
    bucket :: Map Text Text -> Bool -> Text -> Bucket -> IO (Either String ())
    bucket roots present name b = do
      let path = "/" <> TE.encodeUtf8 name
          locked =
            request s.api 30 "GET" s.authority path [("object-lock", "")] "" >>= \case
              Right a | a.status == 200 -> pure (Right ())
              Right _ -> pure (Left "the bucket has no object lock, which only a new bucket gets")
              Left err -> pure (Left err)
          -- Without the bucket, or with one that lacks the declared object
          -- lock, nothing else is tried. Each setting is tried whatever
          -- becomes of the others: RustFS can refuse one for a while, as a
          -- quota while a member is down.
          exists =
            [change "PUT" path [] "" [("x-amz-bucket-object-lock-enabled", "true") | b.objectLock] | not present]
              ++ [locked | present && b.objectLock]
          settings =
            [configure path "versioning" (TE.encodeUtf8 (xml "VersioningConfiguration" (object ["Status" .= (if on then "Enabled" else "Suspended" :: Text)]))) | Just on <- [b.versioning]]
              ++ [put ("/rustfs/admin/v3/quota/" <> TE.encodeUtf8 name) [] (BL.toStrict (encode (object ["quota" .= bytes, "quota_type" .= ("HARD" :: Text)]))) | Just bytes <- [b.quota]]
              ++ [configure path "policy" (BL.toStrict (encode document)) | Just document <- [b.policy]]
              ++ [maybe (pure (Left ("no S3 configuration is called " <> T.unpack key))) (\root -> configure path (TE.encodeUtf8 key) (TE.encodeUtf8 (xml root v))) (Map.lookup key roots) | (key, v) <- Map.toList b.configuration]
      foldM (\result act -> either (pure . Left) (const act) result) (Right ()) exists >>= \case
        Left err -> pure (Left err)
        Right () -> (\errors -> if null errors then Right () else Left (intercalate "; " (nub errors))) . lefts <$> sequence settings
