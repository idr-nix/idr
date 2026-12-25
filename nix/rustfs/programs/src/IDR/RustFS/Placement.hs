-- Root proposes places. Only the value that the mesh committed tells which
-- place a member has and with which pools it starts.
module IDR.RustFS.Placement
  ( Decision (..),
    decide,
    place,
    pools,
    retire,
    identity,
    named,
    fresh,
    current,
    propose,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (elemIndex, find, nub)
import Data.Maybe (catMaybes, fromMaybe, isNothing, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (handOff, private, readOptionalFile, removeIfExists)
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (Proposal (..), Revision, Stored (..), thisVersion)
import IDR.Common.State qualified as State
import IDR.RustFS.Declaration
import IDR.RustFS.Registry
import MAlonzo.Code.IDR.RustFS.Foreign qualified as Kernel
import System.Directory (doesFileExist)
import System.Exit (die)
import System.FilePath ((-<.>), (<.>), (</>))

data Decision
  = Placed
  | Wait
  | Refuse String
  | Propose Registry
  deriving (Eq, Show)

-- Of the waiting members, in their order, those that the kernel gives the
-- places, none on a machine in `taken`.
chosen :: Int -> [Text] -> [Member] -> [Member]
chosen need taken waiting = [m | (m, True) <- zip waiting (Kernel.choose (toInteger need) (map number taken) (map (number . (.machine)) waiting))]
  where
    machines = nub (taken ++ map (.machine) waiting)
    number m = toInteger (fromMaybe 0 (elemIndex m machines))

-- A waiting member takes the first place that an operator emptied, on a
-- machine that has no other member of that pool.
fill :: Registry -> [Member] -> Maybe Registry
fill r waiting = case mapMaybe candidate [(k, i) | (k, pool) <- zip [0 ..] r.pools, (i, Nothing) <- zip [0 ..] pool.members] of
  next : _ -> Just next
  [] -> Nothing
  where
    candidate (k, i) = do
      let pool = r.pools !! k
      m <- case chosen 1 (map (.machine) (catMaybes pool.members)) waiting of
        m : _ -> Just m
        [] -> Nothing
      let taken = Pool (take i pool.members ++ [Just m] ++ drop (i + 1) pool.members) pool.state
      pure r {pools = take k r.pools ++ [taken] ++ drop (k + 1) r.pools, pending = filter (/= m) r.pending}

-- A whole pool of waiting members on machines of their own, once the pools
-- before it serve and the mesh holds all their members: without them the
-- pool could not join, and instances that came for the places of members
-- that are gone wait for those. The first pool is the cluster; a later one
-- joins it.
form :: Registry -> [Text] -> [Member] -> Maybe Registry
form r present waiting
  | all ((== Active) . (.state)) r.pools && all ((`elem` present) . (.name) . snd) (places r) && length taken == r.members =
      Just r {pools = r.pools ++ [Pool (map Just taken) (if null r.pools then Active else Joining)], pending = filter (`notElem` taken) r.pending}
  | otherwise = Nothing
  where
    taken = chosen r.members [] waiting

-- `formatted`: the member's first drive holds a cluster's data. `unset`: no
-- value is stored yet. `present`: the names of the service's other
-- instances that the mesh holds. `serves`: one of them serves.
decide :: Registry -> Member -> Bool -> Bool -> [Text] -> Bool -> Decision
decide r self formatted unset present serves = case placeOf r self.name of
  Just (_, _, held) | held == self -> Placed
  -- The member came with its drive to another machine.
  Just (k, i, _)
    | self.machine `elem` map (.machine) (catMaybes others) -> Refuse "Another member of this RustFS pool runs on this machine."
    | otherwise -> Propose r {pools = take (k - 1) r.pools ++ [Pool (take (i - 1) pool.members ++ [Just self] ++ drop i pool.members) pool.state] ++ drop k r.pools}
    where
      pool = r.pools !! (k - 1)
      others = take (i - 1) pool.members ++ drop i pool.members
  -- An empty drive alone does not tell a new member from one that lost its
  -- data, and a missing value does not tell a new cluster from one whose
  -- value has not arrived.
  Nothing | formatted && unset -> Refuse "This member's drive holds a cluster's data, and the mesh has no places for the cluster yet, its value rustfs-pools: waiting for them."
  Nothing | formatted -> Refuse "No place for this RustFS member, whose drive holds a cluster's data: its place was retired, or the drive came without the member's mesh name. A retired member joins again with empty drives."
  -- A cluster whose places the mesh lost does not begin again as an empty
  -- one.
  Nothing | unset && serves -> Refuse "Members of this RustFS serve, but the mesh has no places for them, its value rustfs-pools: waiting for them."
  Nothing ->
    let pending = if any ((== self.name) . (.name)) r.pending then map (\m -> if m.name == self.name then self else m) r.pending else r.pending ++ [self]
        waiting = filter (\m -> m.name == self.name || m.name `elem` present) pending
        listed = r {pending, founder = r.founder <|> Just self.name}
     in case fill listed waiting <|> form listed present waiting of
          Just next -> Propose next
          Nothing | pending /= r.pending -> Propose listed
          Nothing -> Wait

identity :: FilePath -> IO Text
identity path =
  State.readHeld 1 parseJSON path >>= \case
    State.Held name -> pure name
    _ -> fail "Missing mesh instance name"

-- The names of the service's instances in the mesh's file of them: of all
-- that it knows as `members`, of those that served last as `instances`,
-- each with whether the mesh holds its registration. It does not on a
-- machine that is gone, nor for any instance while this machine's own
-- registration is not known.
recorded :: Text -> FilePath -> IO [(Text, Bool)]
recorded kind file = do
  bytes <- readOptionalFile file
  let names :: Value -> Parser [Maybe (Text, Bool)]
      names = withObject "peers" $ \o -> do
        version <- o .: "version"
        unless (version == (1 :: Int)) $ fail "Unknown mesh peers version"
        o .: Key.fromText kind >>= mapM (withObject "member" (\m -> (\registered -> fmap (,registered)) <$> m .:? "registered" .!= True <*> m .:? "name"))
  pure (maybe [] catMaybes (bytes >>= decodeStrict' >>= parseMaybe names))

-- Those of them that the mesh holds.
named :: Text -> FilePath -> IO [Text]
named kind file = map fst . filter snd <$> recorded kind file

-- The agent has read etcd since the namespace came up or its watch failed.
fresh :: FilePath -> IO Bool
fresh directory = do
  bytes <- readOptionalFile (directory </> "values/.fresh.json")
  pure ((bytes >>= decodeStrict' >>= parseMaybe (withObject "freshness" thisVersion)) == Just ())

-- The stored pools with their revision; none while nothing is stored.
current :: Int -> Declaration -> FilePath -> IO (Maybe Revision, Registry)
current members d file =
  readOptionalFile file >>= \case
    Nothing -> pure (Nothing, new members d.drives)
    Just bytes -> do
      (saved, r) <- either (fail . ((file <> ": ") <>)) pure (stored bytes)
      unless (r.members == members && r.drives == d.drives) $
        fail "idr.rustfs.cluster.members or idr.rustfs.drives differ from the cluster's, which keeps them for good."
      pure (Just saved.revision, r)

propose :: FilePath -> Maybe Revision -> Registry -> IO ()
propose directory revision r = do
  stage <- private "/var/lib/idr-mesh/drafts"
  handOff stage 0o644 (directory </> "proposals" </> valueFile) (BL.toStrict (encode (Proposal revision (asValue r))))

-- Returns once the member has a place. A member without one waits here: for
-- a pool of its own to fill, for a place that an operator emptied, or for
-- good when it can have none, as a member whose place was retired.
place :: FilePath -> Declaration -> IO ()
place directory d = case d.cluster of
  Nothing -> pure ()
  Just cluster -> do
    name <- identity (directory </> "host/instance.json")
    machineId <- BS.readFile "/etc/machine-id"
    let self = Member name (T.pack (show (hashWith SHA256 (TE.encodeUtf8 d.meshId <> machineId))))
        file = directory </> "values" </> T.unpack d.meshId </> valueFile
        peers = directory </> "peers" </> T.unpack d.meshId <.> "json"
        again = threadDelay 1000000
        -- `told`: what the journal last said of the wait. `looks`: how
        -- often in a row the mesh had registered the instance and stored no
        -- pools.
        loop told looks = do
          (revision, r) <- current cluster.members d file
          holds <- mapM (doesFileExist . (</> ".rustfs.sys/format.json")) d.hostDrives
          present <- named "members" peers
          -- Also of those whose registration is not known: they served.
          serve <- recorded "instances" peers
          registered <- doesFileExist ("/run/idr-mesh-agent/registered" </> T.unpack d.unit)
          let formatted = and (take 1 holds)
              wait reason = unless (told == Just reason) (logLine reason) >> again >> loop (Just reason) 0
          case decide r self formatted (isNothing revision) present (not (null serve)) of
            -- A member with its place starts from what the machine has,
            -- also while the mesh cannot register it.
            Placed -> pure ()
            -- RustFS would not take the drive into a set of another place.
            _ | not formatted, number : _ <- [n | (n, True) <- zip [1 :: Int ..] holds] -> wait ("Drive " <> show number <> " of this member holds a cluster's data, but its first drive is empty: a new member starts with all of its drives empty.")
            -- Its unit would only start it again, to the same end.
            Refuse reason -> wait reason
            Propose next
              | not registered -> wait "Waiting for the mesh to register this instance"
              -- The first pools of all are proposed only once the mesh had
              -- a moment to tell of instances that serve.
              | isNothing revision && looks < 5 -> again >> loop told (looks + 1)
              | otherwise -> propose directory revision next >> again >> loop told 0
            Wait -> wait ("Waiting for a place: instances on " <> show (length (nub (map (.machine) (self : r.pending)))) <> " machines wait, and a pool has " <> show cluster.members <> " members")
    logLine "Looking up the place of this RustFS member"
    loop Nothing (0 :: Int)

-- The agent's snapshot includes the observer and every registration at
-- one revision. The workload sees only installed peers and sees them all
-- as absent while its own registration is missing.
observe :: FilePath -> Declaration -> IO (Text, [(Text, Text)])
observe directory d = do
  let unit = T.unpack d.unit
      unavailable = die "This member has no current view of its peers. Try again once the mesh has registered it and read etcd."
      registered = do
        currentView <- fresh directory
        unless currentView unavailable
        State.readHeld 1 parseJSON ("/run/idr-mesh-agent/registered" </> unit) >>= \case
          State.Held ident -> pure (ident :: Text)
          _ -> unavailable
      snapshot ident = withObject "mesh snapshot" $ \o -> do
        self <- o .: "self"
        present <- self .: "registrationPresent"
        service <- self .: "serviceId"
        instanceId <- self .: "instanceId"
        unless (present && service == d.meshId && instanceId == ident) $ fail "Missing registration"
        own <- self .: "instanceName"
        peers <- o .: "peers" >>= mapM peer
        pure (own, catMaybes peers)
      peer p = do
        service <- p .: "serviceId"
        present <- p .: "registrationPresent"
        if service == d.meshId && present
          then do
            health <- p .: "readiness"
            Just <$> ((,) <$> p .: "instanceName" <*> health .: "state")
          else pure Nothing
  before <- registered
  view <- State.readHeld 1 (snapshot before) ("/run/idr-mesh-agent/peers" </> unit <.> "json")
  after <- registered
  case view of
    State.Held known | before == after -> pure known
    _ -> unavailable

-- The places and the instances that wait, for an operator: with a note for
-- each instance that does not serve as this machine sees it. `absent` is one
-- that the mesh does not hold, as on a machine that is down or gone.
pools :: FilePath -> Declaration -> IO ()
pools directory d = case d.cluster of
  Nothing -> die "This RustFS service is no cluster."
  Just cluster -> do
    (revision, r) <- current cluster.members d (directory </> "values" </> T.unpack d.meshId </> valueFile)
    (own, peers) <- observe directory d
    let note m
          | m.name == own = "  this machine"
          | Just status <- lookup m.name peers = if status == "ready" then "" else "  not ready"
          | otherwise = "  absent"
        line m = T.unpack m.name <> note m
    when (isNothing revision) $ putStrLn "No pool yet."
    forM_ (zip [1 ..] r.pools) $ \(k, pool) -> do
      putStrLn ("pool " <> show (k :: Int) <> ", " <> (case pool.state of Joining -> "joining"; Committing -> "committing"; Active -> "active"))
      forM_ (zip [1 ..] pool.members) $ \(i, held) -> putStrLn ("  " <> T.unpack (label k i) <> "  " <> maybe "empty" line held)
    forM_ r.pending $ \m -> putStrLn ("waiting  " <> line m)

-- Empties a place, by its label: its member is gone for good. The next
-- instance that waits takes it, and RustFS fills its drives again.
retire :: FilePath -> Declaration -> Text -> IO ()
retire directory d wanted = case d.cluster of
  Nothing -> die "This RustFS service is no cluster."
  Just cluster -> loop cluster Nothing (30 :: Int)
  where
    file = directory </> "values" </> T.unpack d.meshId </> valueFile
    -- `leaving`: the member whose place a proposal of this run emptied.
    -- `tries`: how often the change is still proposed.
    loop cluster leaving tries = do
      (revision, r) <- current cluster.members d file
      case find ((== wanted) . fst) (places r) of
        Just (_, m) | all (== m) leaving -> do
          (own, peers) <- observe directory d
          when (own == m.name || lookup m.name peers == Just "ready") . die $ T.unpack wanted <> " still serves. Disable its workload first."
          when (m.name `elem` map fst peers) . die $ T.unpack wanted <> " is still registered. Disable its workload and wait until it is absent."
          -- A proposal that the mesh cannot store now is not left for
          -- later, neither as the mesh's agent keeps one that it took up.
          when (tries == 0) $ do
            removeIfExists (directory </> "proposals" </> valueFile)
            removeIfExists (directory </> "proposals" </> (valueFile -<.> "taken"))
            die "The mesh does not store the change. Try again once this machine reaches the mesh's etcd."
          let emptied pool = Pool (map (\held -> if held == Just m then Nothing else held) pool.members) pool.state
          propose directory revision r {pools = map emptied r.pools}
          threadDelay 1000000
          loop cluster (Just m) (tries - 1)
        Just _ -> putStrLn (T.unpack wanted <> " has a new member.")
        Nothing | wanted `elem` [label k i | (k, pool) <- zip [1 ..] r.pools, i <- [1 .. length pool.members]] -> putStrLn (T.unpack wanted <> " is empty.")
        Nothing -> die ("No place " <> T.unpack wanted <> ". The places: " <> unwords (map (T.unpack . fst) (places r)))
