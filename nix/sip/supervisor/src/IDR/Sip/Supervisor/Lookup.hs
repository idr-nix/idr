-- What the mesh and DNS say now: applications' instances, leases, and the
-- addresses of trunks and registrars.
module IDR.Sip.Supervisor.Lookup
  ( Instance (..),
    instances,
    resolved,
    srvRecords,
    Srv (..),
    holds,
    registeredUser,
    Target (..),
    registrar,
    lookupSet,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Char (isDigit)
import Data.List (nub, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (trySync)
import IDR.Sip.Network (Public (..))
import IDR.Sip.Stored (cached, store)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Gateway (Account (..), App (..))
import Network.DNS qualified as DNS
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)

-- An instance of an application: where it takes calls, and its share of
-- them.
data Instance = Instance {uri :: Text, address :: Text, weight :: Int}

data Listed = Listed Text Int

instance FromJSON Listed where
  parseJSON = withObject "instance" $ \o -> Listed <$> o .: "address" <*> o .:? "weight" .!= 1

newtype Peer = Peer [Listed]

instance FromJSON Peer where
  parseJSON = withObject "peer" $ \o -> Peer <$> o .:? "instances" .!= []

-- The instances of an application, as the mesh lists its peer's instances.
-- The mesh can remove the file at any time.
instances :: Text -> App -> IO [Instance]
instances app with = do
  listed <- decoded (peersDirectory </> (T.unpack app ++ ".json"))
  let suffix = if appTransport with == "udp" then "" else ";transport=" <> appTransport with
      found = case listed of
        Just (Peer peers) -> peers
        Nothing -> []
  pure (sortOn uri [Instance ("sip:[" <> at <> "]:" <> T.pack (show (appPort with)) <> suffix) at share | Listed at share <- found])

-- The resolvers of the workload, in order.
resolvers :: IO [String]
resolvers = do
  written <- either (const "") id <$> trySync (readFile "/etc/resolv.conf")
  pure [server | line <- lines written, ["nameserver", server] <- [take 2 (words line)]]

-- The answer to a question from the first resolver that answers it, also
-- that there is no such name, as a stub resolver takes it: the mesh's
-- refuses names outside the mesh, which the next one has. Each resolver has
-- two seconds; nothing when none answers.
asked :: (DNS.Resolver -> IO (Either DNS.DNSError [a])) -> IO (Maybe [a])
asked question = resolvers >>= ask
  where
    ask [] = pure Nothing
    ask (server : rest) = do
      answer <- trySync $ do
        seed <- DNS.makeResolvSeed DNS.defaultResolvConf {DNS.resolvInfo = DNS.RCHostName server, DNS.resolvTimeout = 2000000, DNS.resolvRetry = 1}
        DNS.withResolver seed question
      case answer of
        Right (Right found) -> pure (Just found)
        Right (Left DNS.NameError) -> pure (Just [])
        _ -> ask rest

-- Addresses that a host resolves to, in the resolver's order; none when it
-- does not answer within three seconds. As the system resolves names, with
-- its hosts file and its order of addresses, by a program, which the
-- timeout ends: a lookup in this process could not be interrupted.
resolved :: Text -> IO [Text]
resolved name
  -- No name, as of an SRV record that says that there is no service, has no
  -- address.
  | T.null name = pure []
  | T.any (== ':') name || T.all (\character -> isDigit character || character == '.') name = pure [name]
  | otherwise = do
      (status, found, _) <- readProcessWithExitCode "timeout" ["3", "getent", "ahosts", T.unpack name] ""
      pure $ if status == ExitSuccess then nub [T.pack at | [at, "STREAM"] <- map (take 2 . words) (lines found)] else []

data Srv = Srv {priority :: Int, srvPort :: Int, target :: Text}

-- The targets of an SRV record with their ports, by priority.
srvRecords :: Text -> IO [Srv]
srvRecords record = do
  -- In lower case, as resolvers that change the case of a question answer it.
  found <- asked (`DNS.lookupSRV` TE.encodeUtf8 (T.toLower record))
  pure (sortOn priority [Srv (fromIntegral first) (fromIntegral to) (T.dropWhileEnd (== '.') (TE.decodeUtf8 name)) | (first, _, to, name) <- fromMaybe [] found])

data Lease = Lease Bool Integer

instance FromJSON Lease where
  parseJSON = withObject "lease" $ \o -> Lease <$> o .:? "held" .!= False <*> o .:? "until" .!= 0

-- Whether this instance holds a lease of the gateway, as the mesh reports it.
holds :: Text -> IO Bool
holds name = do
  lease <- decoded (leasesDirectory </> (T.unpack name ++ ".json"))
  time <- seconds
  pure $ case lease of
    Just (Lease held expiry) -> held && expiry > time
    Nothing -> False

-- The user of the address that an account registers. It is secret, as only
-- the provider learns it, and differs between machines.
registeredUser :: Paths -> Text -> IO Text
registeredUser at name = do
  secret <- key at "registration"
  pure (T.take 16 (sha256 (TE.encodeUtf8 (secret <> ":" <> name))))

data Target = Target {targetAddress :: Text, targetPort :: Int} deriving (Eq)

instance FromJSON Target where
  parseJSON = withObject "target" $ \o -> Target <$> o .: "address" <*> o .: "port"

instance ToJSON Target where
  toJSON (Target at to) = object ["address" .= at, "port" .= to]

-- Where an account's registrations go: its registrar's first address in a
-- family that this host has. When none is found, the one found before stays.
registrar :: Paths -> Text -> Account -> Public -> IO (Maybe Target)
registrar at name account public = do
  candidates <- case port account of
    Nothing -> map (\record -> (target record, srvPort record)) <$> srvRecords (accountSrv account)
    Just to -> pure [(host account, to)]
  found <- concat <$> mapM (\(named, to) -> map (`Target` to) <$> resolved named) candidates
  let usable = [candidate | candidate <- found, isJust (if T.any (== ':') (targetAddress candidate) then public6 public else public4 public)]
      cache = runtime at </> "registrars.json"
  known <- fromMaybe Map.empty <$> cached cache :: IO (Map Text Target)
  let previous = Map.lookup name known
  case (found, usable) of
    -- Only a failed lookup keeps the previous address, not one that lists
    -- none of this host's families.
    ([], _) -> pure previous
    (_, []) -> pure Nothing
    (_, first : _) -> do
      -- The same address while DNS lists it, so that registrations do not
      -- move with the order of its answers.
      let chosen = case previous of
            Just kept | kept `elem` usable -> kept
            _ -> first
      store cache (Map.insert name chosen known)
      pure (Just chosen)

-- Addresses of a trunk set without sources: those of its host and of its
-- SRV targets. Each name that is not found keeps what was found for it
-- before, so that a failed lookup does not lose the trunk's calls.
lookupSet :: Paths -> Maybe Text -> [Text] -> IO [Text]
lookupSet at named records = do
  let cache = runtime at </> "resolved.json"
  known <- fromMaybe Map.empty <$> cached cache :: IO (Map Text [Text])
  let remember label found have = do
        let kept = if null found then Map.findWithDefault [] label have else found
        pure (kept, Map.insert label kept have)
      targets have [] = pure ([], have)
      targets have (record : rest) = do
        found <- map target <$> srvRecords record
        (kept, next) <- remember ("srv " <> record) found have
        (others, final) <- targets next rest
        pure (kept ++ others, final)
      hosts have [] = pure ([], have)
      hosts have (name : rest) = do
        found <- resolved name
        (kept, next) <- remember ("host " <> name) found have
        (others, final) <- hosts next rest
        pure (kept ++ others, final)
  (fromSrv, afterSrv) <- targets known records
  (found, final) <- hosts afterSrv (nub (maybe [] pure named ++ fromSrv))
  store cache final
  pure (nub found)
