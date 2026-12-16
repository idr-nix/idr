{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- The node authorities that an API server trusts: those of the newest
-- deployment to any control plane machine, which the mesh delivers as a shared
-- declaration. An authority that this one no longer contains, as after a
-- forced replacement, stays trusted for the declared grace time.
--
-- The API server reloads the client bundle. A separate unit watches the
-- serving bundle. The state also tells the controller
-- manager of this machine whether it still signs with one of them.
module Authorities (settle, follow) where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, void, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.Certificate (Certificate, fingerprint, fingerprintText, parsePem, pem)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Stored (Stored))
import IDR.Common.Readiness (bootSeconds)
import IDR.Common.State (encodeState, readJson, readState)
import MAlonzo.Code.Grace qualified as Grace
import System.FilePath ((</>))

data Settings = Settings
  { -- What this machine's deployment declares, and the stored declaration as
    -- the mesh delivers it.
    own, stored :: FilePath,
    -- The API server's whole bundles as deployed.
    bundles :: PerKind FilePath,
    directory :: FilePath
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o ->
    Settings <$> o .: "own" <*> o .: "stored" <*> o .: "bundles" <*> o .: "directory"

-- Of the workers' client certificates and of their HTTPS certificates.
data PerKind a = PerKind {client, serving :: a}
  deriving (Eq, Functor, Foldable, Traversable)

instance Applicative PerKind where
  pure x = PerKind x x
  PerKind f g <*> PerKind x y = PerKind (f x) (g y)

instance (FromJSON a) => FromJSON (PerKind a) where
  parseJSON = withObject "authorities" $ \o -> PerKind <$> o .: "client" <*> o .: "serving"

instance (ToJSON a) => ToJSON (PerKind a) where
  toJSON k = object ["client" .= client k, "serving" .= serving k]

data Declared = Declared {authorities :: PerKind [Certificate], grace :: Integer}
  deriving (Eq)

-- The stored value: a digest of the delivered file, and the declaration in it
-- with the time when an instance first saw it, in seconds since the epoch.
type Delivery = (Text, Either String (Integer, Declared))

-- The content of the declaration, which the module writes. API servers of
-- another release can read it too.
instance FromJSON Declared where
  parseJSON = withObject "node authorities" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail ("version " ++ show version ++ ", expected 1")
    found <- parseJSON (Object o) >>= traverse certificates
    when (any null found) $ fail "a bundle without a certificate"
    seconds <- o .: "graceSeconds"
    unless (seconds >= 0) $ fail "a negative grace time"
    pure (Declared found seconds)

instance ToJSON Declared where
  toJSON d = object ["authorities" .= fmap (map pem) (authorities d), "graceSeconds" .= grace d]

data State = State
  { -- This machine's declaration and the stored value, as last seen.
    deployed :: Text,
    delivered :: Maybe Text,
    followed :: Declared,
    -- With the deadline of each, in seconds since the boot.
    retiring :: PerKind (Map Certificate Integer),
    switches :: Integer
  }
  deriving (Eq)

instance ToJSON State where
  toJSON s =
    object
      [ "deployed" .= deployed s,
        "delivered" .= delivered s,
        "followed" .= followed s,
        "retiring" .= fmap (map (\(c, until') -> object ["certificate" .= pem c, "until" .= until']) . Map.toList) (retiring s),
        "switches" .= switches s
      ]

instance FromJSON State where
  parseJSON = withObject "state" $ \o ->
    State
      <$> o .: "deployed"
      <*> o .: "delivered"
      <*> (o .: "followed" >>= withObject "followed" (\f -> Declared <$> (f .: "authorities" >>= traverse (traverse one)) <*> f .: "graceSeconds"))
      <*> (o .: "retiring" >>= traverse (fmap Map.fromList . traverse entry))
      <*> o .: "switches"
    where
      one = either fail pure . parsePem
      entry = withObject "retiring" $ \r -> (,) <$> (r .: "certificate" >>= one) <*> r .: "until"

-- The certificates of a bundle, which may have other text around them. One
-- that does not parse would make the API server reject the whole bundle.
certificates :: Text -> Parser [Certificate]
certificates text = case T.breakOn begin text of
  (_, rest)
    | T.null rest -> pure []
    | otherwise -> do
        let (body, after) = T.breakOn end rest
        one <- either fail pure (parsePem (body <> end))
        nub . (one :) <$> certificates (T.drop (T.length end) after)
  where
    begin = "-----BEGIN CERTIFICATE-----"
    end = "-----END CERTIFICATE-----"

digest :: ByteString -> Text
digest bytes = T.pack (show (hash bytes :: Digest SHA256))

-- What the machine deployed or the mesh delivered last is followed. A new
-- deployment so takes effect here also while the mesh cannot store it. When
-- it can, the stored declaration is the newest one of any machine. Malformed
-- values change nothing.
--
-- The grace time counts from when an instance first saw the declaration, so a
-- machine that was away gives a leaked key none. A clock that is ahead there
-- does not make it longer.
next :: Integer -> Integer -> (Text, Declared) -> Maybe Delivery -> Maybe State -> State
next now epoch (ownDigest, mine) value previous = State ownDigest (fst <$> value) current ending count
  where
    arrived = [d | Just (at, Right d) <- [value], Just at /= (previous >>= delivered)]
    (current, left) = case (arrived, previous) of
      ((seen, d) : _, _) -> (d, max 0 (min (grace d) (seen + grace d - epoch)))
      ([], Just s) | deployed s == ownDigest -> (followed s, grace (followed s))
      _ -> (mine, grace mine)
    ending = retire <$> maybe (pure []) (authorities . followed) previous <*> authorities current <*> maybe (pure Map.empty) retiring previous
    retire before after deadlines =
      Map.filter (Grace.trusted now) $
        Map.fromList [(c, Grace.deadline now left (Map.lookup c deadlines)) | c <- before ++ Map.keys deadlines, c `notElem` after]
    count = case previous of
      Just s -> switches s + (if authorities (followed s) == authorities current then 0 else 1)
      Nothing -> 0

-- One look: writes the state, and then the bundles that changed with it, so
-- that the next look completes an interrupted one.
look :: Settings -> Maybe State -> Maybe ByteString -> IO State
look settings previous raw = do
  now <- toInteger <$> bootSeconds
  epoch <- floor <$> getPOSIXTime
  ownBytes <- BS.readFile (own settings)
  mine <- either (fail . ((own settings ++ ": ") ++)) pure (eitherDecodeStrict' ownBytes)
  let value = (\bytes -> (digest bytes, content bytes)) <$> raw
      state = next now epoch (digest ownBytes, mine) value previous
  deployedBundles <- traverse (\path -> BS.readFile path >>= either (fail . ((path ++ ": ") ++)) pure . parseEither certificates . TE.decodeUtf8Lenient) (bundles settings)
  when (Just state /= previous) $ do
    case value of
      Just (at, Left reason) | Just at /= (previous >>= delivered) -> logLine ("Ignoring the stored node authorities: " ++ reason)
      _ -> pure ()
    replace (stateFile settings) (encodeState stateVersion state)
  let trust fixed declaredHere current ending = nub (filter (`notElem` declaredHere) fixed ++ current ++ Map.keys ending)
      wanted = trust <$> deployedBundles <*> authorities mine <*> authorities (followed state) <*> retiring state
  void . sequenceA $ write' <$> PerKind "client" "serving" <*> wanted <*> retiring state
  replace (directory settings </> "metrics.prom") (metrics mine state)
  pure state
  where
    write' kind wanted ending = do
      changed <- replace' (directory settings </> kind ++ ".pem") (TE.encodeUtf8 (T.concat (map pem wanted)))
      when changed $
        logLine $
          "The API server now trusts for "
            ++ kind
            ++ " certificates: "
            ++ names wanted
            ++ (if Map.null ending then "" else ". For a grace time only: " ++ names (Map.keys ending))
    names = T.unpack . T.intercalate ", " . map (T.take 16 . fingerprintText . fingerprint)

content :: ByteString -> Either String (Integer, Declared)
content bytes = do
  Stored _ value <- eitherDecodeStrict' bytes
  parseEither (withObject "declaration" (\o -> (,) <$> o .: "since" <*> o .: "content")) value

metrics :: Declared -> State -> ByteString
metrics mine state =
  TE.encodeUtf8 . T.unlines $
    [ "# HELP idr_kubernetes_node_authority_switches_total Changes of the node authorities that the API server follows since the boot.",
      "# TYPE idr_kubernetes_node_authority_switches_total counter",
      "idr_kubernetes_node_authority_switches_total " <> number (switches state),
      "# HELP idr_kubernetes_node_authorities_retiring Replaced node authorities that the API server still trusts for a grace time.",
      "# TYPE idr_kubernetes_node_authorities_retiring gauge",
      "idr_kubernetes_node_authorities_retiring{certificate=\"client\"} " <> number (Map.size (client (retiring state))),
      "idr_kubernetes_node_authorities_retiring{certificate=\"serving\"} " <> number (Map.size (serving (retiring state))),
      "# HELP idr_kubernetes_node_authorities_deployed Whether the API server follows the node authorities of its own machine's deployment.",
      "# TYPE idr_kubernetes_node_authorities_deployed gauge",
      "idr_kubernetes_node_authorities_deployed " <> number (fromEnum (authorities mine == authorities (followed state)))
    ]
  where
    number :: (Show a) => a -> Text
    number = T.pack . show

stateVersion :: Int
stateVersion = 1

stateFile :: Settings -> FilePath
stateFile settings = directory settings </> "state.json"

replace :: FilePath -> ByteString -> IO ()
replace path contents = void (replace' path contents)

-- Whether the file had other contents.
replace' :: FilePath -> ByteString -> IO Bool
replace' path contents = do
  before <- readOptionalFile path
  let changed = before /= Just contents
  when changed $ privateFile path >>= \file -> write Atomic (Just 0o644) file contents
  pure changed

-- One look, before the API server and `follow` start.
settle :: FilePath -> IO ()
settle path = do
  settings <- readJson path
  previous <- readState stateVersion (stateFile settings)
  void (readOptionalFile (stored settings) >>= look settings previous)

-- Reading the delivered file takes microseconds, so it does that each second
-- and looks closer when the file changed or a grace time ended.
follow :: FilePath -> IO ()
follow path = do
  settings <- readJson path
  let loop state before = do
        threadDelay 1000000
        raw <- readOptionalFile (stored settings)
        now <- toInteger <$> bootSeconds
        let ended = any (not . all (Grace.trusted now)) (maybe (pure Map.empty) retiring state)
        if raw == before && not ended
          then loop state before
          else
            trySync (look settings state raw) >>= \case
              Right new -> loop (Just new) raw
              Left err -> logLine (describe err) >> threadDelay 9000000 >> loop state Nothing
  previous <- readState stateVersion (stateFile settings)
  loop previous Nothing
