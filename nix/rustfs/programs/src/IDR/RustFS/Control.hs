-- The unit that changes the cluster, on every member: only the member that
-- holds the lease acts, while the service follows its declaration.
module IDR.RustFS.Control (control) where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, forever, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (tryChild)
import IDR.Common.State (readState)
import IDR.RustFS.Access qualified as Access
import IDR.RustFS.Declaration
import IDR.RustFS.Expansion
import IDR.RustFS.Http
import IDR.RustFS.Placement (current, fresh, identity, named, propose)
import IDR.RustFS.Registry
import System.CPUTime (getCPUTime)
import System.Clock (Clock (Monotonic), diffTimeSpec, getTime, sec, toNanoSecs)
import System.Environment (getEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((<.>), (</>))

-- What the passes count, for the metrics.
data Counters = Counters
  { passes :: IORef Int,
    failures :: IORef Int,
    lastSeconds :: IORef Double,
    busySeconds :: IORef Double,
    rebalanceFailed :: IORef (Maybe String),
    -- When the cluster was last found or made as declared, or else when
    -- this unit started, and how much of the declaration it refused in the
    -- last pass.
    appliedAt :: IORef Double,
    refused :: IORef Int
  }

-- A pool as RustFS lists it: its number from one, how full it is, its size
-- in bytes, and whether every set of its drives serves.
data PoolUse = PoolUse {number :: Int, used :: Double, total :: Integer, online :: Bool}

instance FromJSON PoolUse where
  parseJSON = withObject "pool" $ \o ->
    PoolUse . (+ 1) <$> o .: "id" <*> o .:? "used" .!= 0 <*> o .:? "totalSize" .!= 0 <*> ((== ("online" :: T.Text)) <$> o .:? "availability" .!= "unknown")

newtype PoolList = PoolList [PoolUse]

instance FromJSON PoolList where
  parseJSON listed = PoolList <$> (parseJSON listed <|> withObject "pools" (.: "pools") listed)

-- While the member holds the lease, by the mesh's file of it.
leaseHeld :: FilePath -> IO Bool
leaseHeld file = do
  bytes <- readOptionalFile file
  now <- getPOSIXTime
  let parsed = withObject "lease" $ \o -> do
        version <- o .: "version"
        held <- o .: "held"
        until' <- o .: "until"
        pure (version == (1 :: Int) && held && fromIntegral (until' :: Integer) > now)
  pure (fromMaybe False (bytes >>= decodeStrict' >>= parseMaybe parsed))

-- Whether the service follows this member's declaration, as the mesh's
-- check answers.
declared :: [String] -> IO Bool
declared = \case
  [] -> pure False
  program : arguments -> (\(code, _, _) -> code == ExitSuccess) <$> tryChild program arguments ""

control :: Declaration -> IO ()
control d = do
  manager <- newManager
  credentials <- getEnv "CREDENTIALS_DIRECTORY"
  secret <- BC.strip <$> BS.readFile (credentials </> "secret-key")
  previous <- BC.strip <$> BS.readFile (credentials </> "previous-secret-key")
  sent <- newIORef 0
  gaveUp <- newIORef Nothing
  -- The control unit seals its own credentials at startup. Cache the
  -- mesh's answer for just the shared revision it checked in this pass.
  follows <- newIORef Nothing
  lastThorough <- newIORef Nothing
  -- The pools' use, which the member with the lease asks for once a minute.
  usage <- newIORef (Nothing :: Maybe Integer, [] :: [PoolUse])
  -- Since when each waiting instance has been gone from the mesh.
  gone <- newIORef (Map.empty :: Map.Map T.Text Integer)
  -- Since when a rebalance has been due.
  dueSince <- newIORef (Nothing :: Maybe Integer)
  said <- newIORef (Map.empty :: Map.Map String Integer)
  started <- realToFrac <$> getPOSIXTime
  counters <- Counters <$> newIORef 0 <*> newIORef 0 <*> newIORef 0 <*> newIORef 0 <*> newIORef Nothing <*> newIORef started <*> newIORef 0
  let settings = d.control
      own = "[::1]:" <> T.pack (show d.port)
      localApi = Api manager (Credentials settings.accessKey secret previous settings.region) sent (pure True)
      api = localApi {mayWrite = entitled}
      -- What a pass repeats while nothing changes, once in ten minutes.
      say line = do
        now <- toInteger . sec <$> getTime Monotonic
        recent <- Map.filter (> now - 600) <$> readIORef said
        writeIORef said (Map.insert line now recent)
        when (Map.notMember line recent) (logLine line)
      shared = settings.directory </> "values" </> T.unpack d.meshId
      declaration = shared </> "rustfs-access.json"
      entitled = maybe (pure True) authorized settings.lease
      authorized lease = do
        checked <-
          readIORef follows >>= \case
            Just result -> pure result
            Nothing -> do
              observed <- readOptionalFile declaration
              ok <- declared settings.check
              let result = if ok then observed else Nothing
              result <$ writeIORef follows (Just result)
        case checked of
          Nothing -> pure False
          Just expected -> do
            currentValue <- readOptionalFile declaration
            live <- fresh settings.directory
            if live && currentValue == Just expected then leaseHeld lease else pure False
      context = Context {declaration = d, api, directory = settings.directory, gaveUp, say}
      access = Access.Settings {api, say, authority = own, file = settings.access, keys = credentials </> settings.keys, directory = settings.directory, owner = d.meshId <$ settings.lease, rootKey = secret}
      file = shared </> valueFile
      pools = case d.cluster of
        Nothing -> pure Nothing
        Just cluster -> Just <$> current cluster.members d file
      -- Only a later revision of the pools this member started with can
      -- retire it. A new cluster after a loss of mesh values cannot.
      fence name = \case
        Just (Just revision, r)
          | Nothing <- placeOf r name,
            Just founder <- r.founder -> do
              startedWith <- readState 1 (clusterFile d)
              let retired (member, cluster, since) = name == member && founder == cluster && since < revision
              serves <- if any retired startedWith then alive manager own else pure False
              when serves $ do
                logLine "This member's place was retired: stopping its RustFS"
                stopped <- requestJson localApi 30 "POST" own "/rustfs/admin/v3/service" [("action", "stop")] Nothing :: IO (Either String Value)
                either (\err -> logLine ("RustFS does not stop: " <> err)) (const (pure ())) stopped
        _ -> pure ()
      -- A waiting instance holds nothing and registers again when it
      -- returns, so the member with the lease forgets one that the mesh has
      -- not known for ten minutes.
      forget revision r = do
        now <- toInteger . sec <$> getTime Monotonic
        present <- named "members" (settings.directory </> "peers" </> T.unpack d.meshId <.> "json")
        seen <- readIORef gone
        let absent = Map.fromList [(m.name, Map.findWithDefault now m.name seen) | m <- r.pending, m.name `notElem` present]
            lost = Map.keys (Map.filter (<= now - 600) absent)
        writeIORef gone absent
        ok <- if null lost then pure False else entitled
        when ok $ do
          logLine ("Forgetting waiting instances that are gone: " <> unwords (map T.unpack lost))
          propose settings.directory revision r {pending = filter ((`notElem` lost) . (.name)) r.pending}
      -- The mesh names the instance once it registered it.
      instanceName told =
        trySync (identity (settings.directory </> "host/instance.json")) >>= \case
          Right known -> pure known
          Left _ -> do
            when (not told) (logLine "Waiting for the mesh to name this instance")
            threadDelay 2000000
            instanceName True
  name <- traverse (const (instanceName False)) d.cluster
  forever $ do
    began <- getTime Monotonic
    writeIORef follows Nothing
    held <- maybe (pure True) leaseHeld settings.lease
    outcome <- trySync $ do
      found <- pools
      before <- readIORef sent
      forM_ name (`fence` found)
      failure <- case found of
        Just (revision, r)
          | held, Just (number, pool) <- joiner r -> Nothing <$ expand context revision r number pool
          | held, Just due <- r.due -> rebalance context revision r due
          | held -> Nothing <$ forget revision r
        _ -> pure Nothing
      told <- readIORef counters.rebalanceFailed
      when (failure /= told) $ do
        forM_ failure $ \reason -> logLine ("RustFS reports a failed rebalance: " <> reason)
        writeIORef counters.rebalanceFailed failure
      -- Once an hour the pass also looks for declared things that are gone.
      now <- toNanoSecs <$> getTime Monotonic
      thorough <- maybe True (\at -> now - at >= 3600 * 1000000000) <$> readIORef lastThorough
      applied <- if held then Access.apply access thorough else pure (Just (Access.Outcome True 0))
      forM_ applied $ \result -> do
        when (held && thorough) $ writeIORef lastThorough (Just now)
        writeIORef counters.refused result.refused
        when (held && result.current) $ getPOSIXTime >>= writeIORef counters.appliedAt . realToFrac
      (asked, _) <- readIORef usage
      if not held
        then writeIORef usage (Nothing, [])
        else when (maybe True (\at -> now - at >= 60 * 1000000000) asked) $ do
          listed <- requestJson api 30 "GET" own "/rustfs/admin/v3/pools/list" [] Nothing
          uses <- either (\err -> [] <$ say ("RustFS does not list its pools: " <> err)) (\(PoolList pools') -> pure pools') listed
          writeIORef usage (Just now, uses)
      after <- readIORef sent
      if held
        then when (after /= before) $ do
          modifyIORef' counters.passes (+ 1)
          ended <- getTime Monotonic
          let seconds = fromIntegral (toNanoSecs (diffTimeSpec ended began)) / 1e9
          writeIORef counters.lastSeconds seconds
          modifyIORef' counters.busySeconds (+ seconds)
        else writeIORef counters.lastSeconds 0
      let due = maybe False (isJust . (.due) . snd) found
      since <- if due then Just . fromMaybe (now `div` 1000000000) <$> readIORef dueSince else pure Nothing
      writeIORef dueSince since
      -- A pool on its way in is followed closely, and a rebalance at its
      -- beginning: one of much data takes days. What RustFS refused is
      -- tried again less often.
      let wait
            | maybe False (isJust . joiner . snd) found || maybe False (\at -> now `div` 1000000000 - at < 120) since = 5
            | maybe False ((> 0) . (.refused)) applied = 60
            | maybe True (not . (.current)) applied = 5
            | due = 60
            | otherwise = 15
      pure (wait, found)
    (wait, found) <- case outcome of
      Right result -> pure result
      Left err -> do
        modifyIORef' counters.failures (+ 1)
        logLine ("A pass failed: " <> describe err)
        pure (5, Nothing)
    health manager own >>= \answer -> do
      (_, uses) <- readIORef usage
      -- A member that waits for a place or for its pool to join is not
      -- missed.
      let expected = maybe True (\known -> maybe False (elem known . map ((.name) . snd) . serving . snd) found) name
      report settings.metrics held expected answer uses (snd <$> found) counters sent
    threadDelay (wait * 1000000)

-- The metrics, in the Prometheus text format, for the machine's collector.
report :: FilePath -> Bool -> Bool -> Health -> [PoolUse] -> Maybe Registry -> Counters -> IORef Int -> IO ()
report file held expected own uses found counters sent = do
  passes <- readIORef counters.passes
  failures <- readIORef counters.failures
  seconds <- readIORef counters.lastSeconds
  busy <- readIORef counters.busySeconds
  requests <- readIORef sent
  failed <- isJust <$> readIORef counters.rebalanceFailed
  appliedAt <- readIORef counters.appliedAt
  refused <- readIORef counters.refused
  cpu <- getCPUTime
  let gauge name help value = ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " gauge", name <> " " <> value]
      counter name help value = ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " counter", name <> " " <> value]
      flag b = if b then "1" else "0" :: String
      cluster r =
        [ "# HELP idr_rustfs_pools Pools of the cluster by how far they are.",
          "# TYPE idr_rustfs_pools gauge"
        ]
          ++ [ "idr_rustfs_pools{state=\"" <> name <> "\"} " <> show (length (filter ((== state) . (.state)) r.pools))
             | (name, state) <- [("active", Active), ("joining", Joining), ("committing", Committing)]
             ]
          ++ gauge "idr_rustfs_waiting_members" "Instances that wait for a place in a pool." (show (length r.pending))
          ++ gauge "idr_rustfs_empty_places" "Places whose member was retired and that no instance took yet." (show (length (concatMap (.members) r.pools) - length (catMaybes (concatMap (.members) r.pools))))
          ++ gauge "idr_rustfs_rebalance_due" "Whether a pool that joined waits for the objects to spread to it." (flag (isJust r.due))
      labelled name help kind rows = ["# HELP " <> name <> " " <> help, "# TYPE " <> name <> " " <> kind] ++ [name <> "{pool=\"" <> show u.number <> "\"} " <> value | (u, value) <- rows]
      text =
        unlines $
          (if expected then gauge "idr_rustfs_ready" "Whether this member serves, once it has a place in a pool that does." (flag own.ready) else [])
            -- A member that does not answer tells nothing of the drives,
            -- and one that waits for its pool to join has none yet.
            ++ ( if expected && own.answers
                   then
                     gauge "idr_rustfs_read_quorum" "Whether this member can read every set of drives." (flag own.readQuorum)
                       ++ gauge "idr_rustfs_write_quorum" "Whether this member can write to every set of drives." (flag own.writeQuorum)
                       ++ gauge "idr_rustfs_unavailable_drives" "Drives of the cluster that this member does not reach." (show own.unavailable)
                   else []
               )
            ++ (if null uses then [] else labelled "idr_rustfs_pool_used_ratio" "Used share of the pool's space, as the member with the lease reads it." "gauge" [(u, show u.used) | u <- uses])
            ++ (if null uses then [] else labelled "idr_rustfs_pool_size_bytes" "Size of the pool, as the member with the lease reads it." "gauge" [(u, show u.total) | u <- uses])
            ++ (if null uses then [] else labelled "idr_rustfs_pool_online" "Whether every set of the pool's drives serves, as the member with the lease reads it." "gauge" [(u, flag u.online) | u <- uses])
            ++ gauge "idr_rustfs_control_lease" "Whether this member holds the lease to change the cluster." (flag held)
            ++ maybe [] cluster found
            ++ gauge "idr_rustfs_rebalance_failed" "Whether RustFS reported a failed rebalance to this member." (flag failed)
            ++ gauge "idr_rustfs_access_applied_time_seconds" "When this member last found or made the buckets, policies and users as declared, or else when its control unit started, in seconds since 1970." (show appliedAt)
            ++ gauge "idr_rustfs_access_refused" "Declared buckets, policies and users that the cluster refused in this member's last pass." (show refused)
            ++ counter "idr_rustfs_control_passes_total" "Passes in which this member worked on the cluster." (show passes)
            ++ counter "idr_rustfs_control_failures_total" "Passes that ended with an error." (show failures)
            ++ counter "idr_rustfs_control_requests_total" "Requests that this member sent to RustFS for the cluster." (show requests)
            ++ gauge "idr_rustfs_control_pass_seconds" "Duration of the last pass that worked on the cluster." (show seconds)
            ++ counter "idr_rustfs_control_busy_seconds_total" "Duration of all passes that worked on the cluster." (show busy)
            ++ counter "idr_rustfs_control_cpu_seconds_total" "CPU time of this unit." (show (fromIntegral cpu / 1e12 :: Double))
  target <- privateFile file
  write Atomic (Just 0o644) target (BC.pack text)
