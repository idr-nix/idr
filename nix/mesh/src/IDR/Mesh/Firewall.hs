{-# LANGUAGE OverloadedStrings #-}

-- A workload's firewall is a set of nftables tables in its namespace, which
-- the workload cannot change: the mesh's own, for what its peers may connect
-- to, and those that the service declares. Each carries the workload's alias
-- as its comment, which tells them from tables of anyone else, so that no
-- state is kept: the tables with the alias that are no longer declared go.
-- One transaction makes a change, so no packet sees half of it.
module IDR.Mesh.Firewall (install, remove, owner, apply, unmark, refresh, State (..), state) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Monad (forM, unless)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (intercalate, isPrefixOf, stripPrefix)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Text qualified as T
import IDR.Common.State (decodeJson)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common (describe, listIfPresent, logLine, readJson, removeIfExists, touch, trySync)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.PeerData (lowerHex)
import IDR.Netlink.Nft qualified as Nft
import System.Directory (canonicalizePath)
import System.Exit (ExitCode (..))
import System.FilePath ((<.>), (</>))
import UnliftIO.Async (pooledForConcurrentlyN)

-- A table's family and name. Declared ones are checked, as they become part
-- of an nftables script.
data Table = Table String String deriving (Eq)

shown :: Table -> String
shown (Table family name) = family ++ " " ++ name

instance FromJSON Table where
  parseJSON = withObject "nftables table" $ \o -> do
    family <- o .: "family"
    name <- o .: "name"
    unless (family `elem` ["ip", "ip6", "inet", "arp", "bridge"] && identifier name) $
      fail "Invalid nftables table"
    pure (Table family name)
    where
      identifier name = case name of
        first : rest -> all word (first : rest) && not (isDigit first) && length name <= 64
        [] -> False
      word c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '_'

-- The version names the table's rules, so that those a namespace has are known.
data Declared = Declared {table :: Table, version :: String, rules :: FilePath} deriving (Eq)

instance FromJSON Declared where
  parseJSON = withObject "mesh firewall table" $ \o -> do
    d <- Declared <$> parseJSON (Object o) <*> o .: "version" <*> o .: "rules"
    unless (lowerHex 32 (T.pack (version d))) $ fail "Invalid mesh firewall version"
    pure d

data Profile = Profile {alias :: String, tables :: [Declared]} deriving (Eq)

instance FromJSON Profile where
  parseJSON = withObject "mesh firewall" $ \o -> do
    p <- Profile <$> o .: "alias" <*> o .: "tables"
    unless (maybe False (lowerHex 32 . T.pack) (stripPrefix "idr-mesh-firewall-" (alias p))) $
      fail "Invalid mesh firewall alias"
    pure p

-- The comment of a declared table: whose it is, and of which rules.
mark :: Profile -> Declared -> String
mark p d = alias p ++ " " ++ version d

-- The namespace's tables, each with its comment.
installed :: MVar () -> NS.Handle -> IO [(Table, Maybe String)]
installed lock pin = do
  raw <- withMVar lock (const (Nft.tables (NS.path pin)))
  snapshot <- decodeJson "nft list tables" raw
  either fail pure (parseEither listed snapshot)

listed :: Object -> Parser [(Table, Maybe String)]
listed ruleset = do
  entries <- ruleset .: "nftables" :: Parser [Object]
  found <- catMaybes <$> traverse (.:? "table") entries
  forM found $ \t -> (,) <$> (Table <$> t .: "family" <*> t .: "name") <*> t .:? "comment"

profileFile, stepFile :: NS.Workload -> FilePath
profileFile service = "/etc/idr-mesh/firewall" </> A.profile (NS.serviceName service) <.> "json"
-- Tells the workload's start that its firewall is there; see shared.nix.
stepFile service = "/run/idr-mesh-steps" </> NS.serviceName service </> "firewall"

-- What a namespace's tables are to a profile: tables of its names that are
-- someone else's, tables of its own that it no longer has, and those that the
-- namespace lacks or has with other rules.
data Found = Found {unowned, stale :: [Table], due :: [Declared]}

current :: Found -> Bool
current found = null (stale found) && null (due found)

compare' :: Profile -> [(Table, Maybe String)] -> Found
compare' p found =
  Found
    { unowned = [t | (t, comment) <- found, t `elem` names, not (owned comment)],
      stale = [t | (t, comment) <- found, owned comment, t `notElem` names],
      due = [d | d <- tables p, (table d, Just (mark p d)) `notElem` found]
    }
  where
    names = map table (tables p)
    owned comment = (takeWhile (/= ' ') <$> comment) == Just (alias p)

-- Replaces the workload's tables whose rules changed, and removes the ones it
-- had that are no longer declared. Never adopts or removes a table merely
-- because its name matches. A table that already is of its rules stays as it
-- is, with its counters and sets. A deployment may replace the profile
-- meanwhile, and its own run may finish first: the profile is read again
-- afterwards, until the namespace has its rules.
install :: MVar () -> NS.Workload -> IO ()
install lock service = do
  p <- readJson (profileFile service)
  let pin = NS.Pinned service
  present <- NS.available pin
  unless present $ fail ("Missing mesh workload namespace " ++ NS.path pin)
  before <- compare' p <$> installed lock pin
  unless (null (unowned before)) $
    fail ("Refusing to replace unowned nftables tables in " ++ NS.path pin ++ ": " ++ names (unowned before))
  unless (current before) $ do
    sources <- traverse (source . rules) (due before)
    let script = unlines (["delete table " ++ shown t | t <- stale before] ++ ["include \"" ++ file ++ "\"" | file <- sources])
    (status, _, err) <- NS.tryRun pin ["nft", "--file", "-"] script
    unless (status == ExitSuccess) $ fail ("Could not apply the mesh firewall in " ++ NS.path pin ++ ": " ++ err)
    after <- compare' p <$> installed lock pin
    unless (null (due after)) $
      fail ("Mesh firewall tables were not installed in " ++ NS.path pin ++ ": " ++ names (map table (due after)))
  latest <- readJson (profileFile service)
  unless (latest == p) $ install lock service
  where
    names = intercalate ", " . map shown
    source declared = do
      file <- canonicalizePath declared
      unless ("/nix/store/" `isPrefixOf` file && all (`notElem` ("\"\\\n" :: String)) file) $
        fail "Expected mesh firewall rules from the Nix store"
      pure file

owner :: NS.Workload -> IO String
owner = fmap alias . readJson . profileFile

-- An attached namespace outlives the tunnel. A removed template no
-- longer has a profile, so removal checks the recorded owner directly.
remove :: MVar () -> NS.Workload -> String -> IO ()
remove lock service expectedOwner = do
  let pin = NS.Pinned service
      own = Table "inet" "idr_mesh_firewall"
  tablesNow <- installed lock pin
  case lookup own tablesNow of
    Nothing -> pure ()
    Just (Just mark') | takeWhile (/= ' ') mark' == expectedOwner -> NS.run pin ("nft" : words ("delete table " ++ shown own))
    _ -> fail "Unowned firewall in attached namespace"

-- For the status of a workload that is up: whether its tables are not those
-- of the configuration's rules, and how many packets from the mesh
-- its firewall refused since its rules last changed.
data State = State {outdated :: Bool, refused :: Int}

state :: MVar () -> NS.Workload -> IO State
state lock service = do
  p <- readJson (profileFile service)
  let pin = NS.Pinned service
  found <- compare' p <$> installed lock pin
  -- Without the configured tables, there is no chain to read, and the
  -- workload is still told apart from one whose state cannot be read.
  if not (current found)
    then pure (State True 0)
    else do
      raw <- withMVar lock (const (Nft.chain (NS.path pin) ("inet", "idr_mesh_firewall", "mesh_input")))
      snapshot <- decodeJson "nft list chain" raw
      State False <$> either fail pure (parseEither counted snapshot)
  where
    -- The counters of the rules that reject, not of the workload's own
    -- rules, whose counters may also be named ones, without a count here.
    counted :: Object -> Parser Int
    counted listing = do
      entries <- listing .: "nftables" :: Parser [Object]
      found <- catMaybes <$> traverse (.:? "rule") entries :: Parser [Object]
      expressions <- traverse (.: "expr") found :: Parser [[Object]]
      counters <- traverse (.:? "counter") (concat (filter (any (KM.member "reject")) expressions)) :: Parser [Maybe Value]
      sum <$> traverse (.: "packets") [counter | Just (Object counter) <- counters]

-- Before the workload starts: its start needs the step file.
apply :: NS.Workload -> IO ()
apply service = do
  unmark service
  lock <- newMVar ()
  install lock service
  touch (stepFile service)

unmark :: NS.Workload -> IO ()
unmark = removeIfExists . stepFile

-- A deployment's rules, for the workloads that have a namespace: the others
-- get theirs when they start. Each is tried, so that one that fails does not
-- keep the others' rules from them, and again when it failed while its
-- namespace was replaced; a workload that stopped meanwhile took its
-- namespace with it.
refresh :: IO ()
refresh = do
  lock <- newMVar ()
  files <- listIfPresent "/etc/idr-mesh/firewall"
  services <- either fail pure (traverse NS.parseService (mapMaybe (stripSuffix ".json") files))
  failed <- fmap concat . pooledForConcurrentlyN 8 services $ \service -> do
    let attempt = do
          present <- NS.available (NS.Pinned service)
          if present then either (Just . describe) (const Nothing) <$> trySync (install lock service) else pure Nothing
    first <- attempt
    result <- maybe (pure Nothing) (const attempt) first
    case result of
      Nothing -> pure []
      Just err -> do
        logLine ("mesh firewall of " ++ NS.serviceName service ++ ": " ++ err)
        pure [NS.serviceName service]
  unless (null failed) $ fail ("Could not apply the mesh firewall of " ++ intercalate ", " failed)
  where
    stripSuffix suffix name = reverse <$> stripPrefix (reverse suffix) (reverse name)
