{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Network.Daemon (serve, preflight, releaseHosts, retire, status, request, waitForUnit, metrics, configFile) where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, cancel, concurrently_, poll)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Concurrent.STM
import Control.Exception (finally)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson (FromJSON, ToJSON, encode, object, (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.Char (isHexDigit)
import Data.IORef
import Data.List (isSuffixOf, nub, (\\))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing)
import Data.Set qualified as S
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.NetworkNamespace qualified as NS
import IDR.Common.Process (callChild, limitDescriptors)
import IDR.Common.State (decodeJson, encodeState, readJson, readSaved)
import IDR.Network.Announced qualified as Announced
import IDR.Network.Config as Config
import IDR.Network.Connectivity qualified as Connectivity
import IDR.Network.Firewall qualified as Firewall
import IDR.Network.Handoff qualified as Handoff
import IDR.Network.Kernel
import IDR.Network.Link qualified as Link
import IDR.Network.MTU qualified as MTU
import IDR.Network.Metrics qualified as Metrics
import IDR.Network.Netlink (inspect, neighbours)
import IDR.Network.Performance qualified as Perf
import IDR.Network.Routing qualified as Routing
import IDR.Network.Watch qualified as Watch
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.Posix.Files (fileID, getFileStatus)
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP)
import System.Systemd.Daemon (notifyReady)
import System.Timeout (timeout)
import UnliftIO.Async (pooledForConcurrentlyN, pooledForConcurrentlyN_)

configFile, statusFile, staging, readyDir :: FilePath
configFile = "/etc/idr-network/config.json"
statusFile = runtime </> "status.json"
staging = runtime </> "resources"
readyDir = runtime </> "ready"

data Report = Report
  { generation :: String,
    observed :: [Name],
    scanned :: Maybe [Name],
    linkCount :: Int,
    devices :: [String],
    pending :: [String],
    blocked :: [String],
    errors :: Map String String,
    draining :: Int,
    committed :: Bool,
    started :: Double,
    duration :: Double,
    reconciliations :: Integer,
    performance :: Maybe Perf.Stats,
    wireguardMTU :: Maybe MTU.Stats,
    wireguardMTUErrors :: Maybe (Map String String),
    connectivity :: Maybe Connectivity.Progress,
    failures :: Integer
  }
  deriving (Generic, FromJSON, ToJSON)

failure :: Report -> Bool
failure r = not (null r.errors && null r.blocked)

-- Work to repeat sooner than the next periodic scan.
unfinished :: Report -> Bool
unfinished r = failure r || r.draining /= 0 || maybe False (.pending) r.connectivity

logEvent :: (ToJSON a) => String -> a -> IO ()
logEvent event message = logLine (BL.unpack (encode (object ["event" .= event, "message" .= message])))

type Faults = IORef (Map String String)

observe :: Faults -> String -> IO a -> IO (Maybe a)
observe errors resource act =
  trySync act >>= \case
    Left err -> Nothing <$ atomicModifyIORef' errors (\m -> (M.insert resource (describe err) m, ()))
    Right v -> pure (Just v)

forResources :: (Ord k) => Int -> [k] -> (k -> IO (Maybe a)) -> IO (Map k a)
forResources n keys act = M.fromList . catMaybes <$> pooledForConcurrentlyN n keys (\key -> fmap (key,) <$> act key)

preflight :: Config -> IO ()
preflight cfg = do
  old <- journal Nothing
  validateTransition cfg old

validateTransition :: Config -> [(FilePath, Config)] -> IO ()
validateTransition cfg old = do
  applied <- readSaved 1 (runtime </> "applied.json")
  forM_ old $ \(_, previous) -> Handoff.checkReceiverAddresses cfg.namespaces applied previous

-- Record resources before the first mutation and forget them only
-- after all of their resources have been retired.
record :: BS.ByteString -> Config -> IO [(FilePath, Config)]
record raw cfg = do
  let here = staging </> cfg.generation ++ ".json"
  exists <- doesFileExist here
  old <- journal (Just here)
  unless exists $ do
    validateTransition cfg old
    File.privateFile here >>= \f -> File.write File.Atomic (Just 0o600) f raw
  pure old

journal :: Maybe FilePath -> IO [(FilePath, Config)]
journal except = do
  files <- File.listIfPresent staging
  forM [staging </> f | f <- files, ".json" `isSuffixOf` f, Just (staging </> f) /= except] $ \path ->
    (path,) <$> readJson path

-- A generation predating the daemon has no retire unit. Return the
-- persistent host namespaces before its firewall tries to recreate the
-- old root link. Private namespaces can still have running clients.
releaseHosts :: IO ()
releaseHosts = do
  old <- journal Nothing
  mtuFaults <- newIORef M.empty
  let hosts = [Name "root", Name "physical"]
  forM_ old $ \(_, cfg) -> do
    let spaces = cfg.namespaces
        targets = filter (\t -> t.namespace `elem` hosts) cfg.wireguardMTU
    void (MTU.retire (observe mtuFaults) Nothing cfg {Config.wireguardMTU = targets})
    forM_ hosts $ \name ->
      forM_ (M.lookup name spaces) $ \ns -> do
        present <- NS.available (NS.Pin ns.path "")
        when present $ do
          forM_ (connections spaces name) $ \l -> Link.disconnect spaces l
          Routing.removeRoutes ns
          Link.clear ns
          Firewall.retireTables name ns
  checkRetirement mtuFaults

-- With no daemon left to retry, report MTU failures after releasing
-- the rest of the network. Leave the journal available for a retry.
checkRetirement :: Faults -> IO ()
checkRetirement faults = do
  errors <- readIORef faults
  unless (M.null errors) (fail ("WireGuard MTU cleanup failed: " ++ show errors))

-- Only a switch that disables the module requests this. Stopping or
-- restarting the daemon must leave running workloads connected.
retire :: IO ()
retire = do
  active <- doesFileExist configFile
  when active (fail "Cannot retire an enabled network configuration")
  old <- journal Nothing
  mtuFaults <- newIORef M.empty
  forM_ old $ \(path, cfg) -> do
    cleaned <- MTU.retire (observe mtuFaults) Nothing cfg
    Handoff.retire Nothing cfg []
    forM_ (M.toList cfg.namespaces) $ \(name, ns) -> do
      let receipt = runtime </> udpReceipt name
      -- Host namespaces survive retirement. A cached DNAT binding can
      -- keep intercepting the same UDP flow after the table disappears.
      unless (isJust ns.public) $ do
        previous <- readSaved 1 receipt
        Handoff.prune ns previous (Firewall.DatagramPolicy [] [] [] (Just M.empty) (Just []))
      File.removeIfExists receipt
    when cleaned (File.removeIfExists path)
  File.listIfPresent readyDir >>= mapM_ (File.removeIfExists . (readyDir </>))
  forM_ ["status.json", "applied.json", "opened.json", "switch.json", "connectivity.json"] $ \file -> File.removeIfExists (runtime </> file)
  -- The retire unit is conditioned on the root pin and needs it to
  -- retry any host routes still recorded in the journal.
  checkRetirement mtuFaults
  let root = runtime </> "root"
  pinned <- NS.available (NS.Pin root "")
  when pinned (callChild "umount" [root])
  File.removeIfExists root

udpReceipt :: Name -> String
udpReceipt name = "udp-" ++ digest name.label

-- During a handoff clients still reach the old receiver until the
-- publisher commits its DNAT transaction. Keep both paths prepared. A
-- draining link has no outbound grant of its own.
retained :: Topology -> [(Topology, Link)] -> Topology
retained = foldr add
  where
    add (old, l) = insert old l . insert old (reverseLink l)
    insert old l = M.adjust extend l.here
      where
        extend s =
          s
            { links = M.insertWith merge l.there endpoint s.links,
              ipv4 = s.ipv4 <|> (if l.local.ipv4 then (old M.! l.here).ipv4 else Nothing)
            }
        endpoint = l.local {routes = [], inbound = [], early = [], input = "", output = "", channel = Nothing}
        merge previous new = new {publish = nub (new.publish ++ previous.publish), ipv4 = new.ipv4 || previous.ipv4, symmetric = new.symmetric || (previous.symmetric && not (null previous.publish))}

interfaces :: Config -> [Config] -> Faults -> Map Name Firewall.Guarded -> Topology -> [String] -> IO ([String], [Interface])
interfaces cfg stale faults guards reused presentBefore = do
  let uplink = if M.member (Name "physical") cfg.namespaces then Name "physical" else Name "root"
      key d = d.namespace.label ++ "/" ++ d.nic.device
  results <- forM cfg.devices $ \d -> do
    present <- case M.lookup d.namespace guards of
      Nothing -> pure (M.member d.namespace reused && elem (key d) presentBefore)
      Just g -> do
        result <- observe faults (key d) $ do
          Handoff.releaseFor cfg stale d
          Link.attach cfg.namespaces uplink g d
        pure (result == Just True)
    pure (d, present)
  pure ([key d | (d, True) <- results], [d | (d, False) <- results])

requirements :: Config -> Map Name a -> [(Name, Name)] -> [Interface] -> IO ([String], [Name])
requirements cfg active good absent = do
  let pending = [d.namespace.label ++ "/" ++ d.nic.device | d <- absent, d.required]
      valid _ r =
        M.member r.namespace active
          && all (\d -> d.namespace /= r.namespace || not (d.required || d.nic `elem` r.interfaces)) absent
          && all (\peer -> (r.namespace, peer) `elem` good) r.requiredLinks
          && all (\l -> not l.local.required || (l.here, l.there) `elem` good) (connections cfg.namespaces r.namespace)
      (permitted, denied) = M.partitionWithKey valid cfg.units
      allowed = M.keys permitted
      blocked = M.keys denied
  now <- File.listIfPresent readyDir
  forM_ now $ \unit -> unless (unit `elem` allowed) (File.removeIfExists (readyDir </> unit))
  forM_ allowed $ \unit -> do
    let path = readyDir </> unit
    saved <- readSaved 1 path
    unless (saved == Just cfg.generation) $ do
      marker <- File.privateFile path
      File.write File.Atomic (Just 0o644) marker (encodeState 1 cfg.generation)
  pure (pending ++ blocked, map (.namespace) (M.elems denied))

-- Only a successful, fully committed pass can supply the untouched
-- endpoints. A failed partial pass forces the next pass to check everything.
data Scan = Full | Changed (S.Set Name) deriving (Eq)

mergeScan :: Scan -> Scan -> Scan
mergeScan (Changed a) (Changed b) = Changed (S.union a b)
mergeScan _ _ = Full

reconcile :: MTU.Tracker -> Connectivity.Source -> Maybe (Int, Int) -> Maybe Report -> Map String Int -> String -> Scan -> IO (Report, Config, Bool)
reconcile mtu source workspaceId previous notices trigger requested = do
  started <- getMonotonicTime
  (mark, samples) <- Perf.start started
  raw <- BS.readFile configFile
  cfg <- workspaceRoutes workspaceId <$> decodeJson configFile raw
  let ns = cfg.namespaces
  stale <- record raw cfg
  switch <- readSaved 1 (runtime </> "switch.json")
  -- libnftables has process-wide parser state. Keep its calls serialized.
  nft <- newMVar ()
  let firewall action = withMVar nft (const action)
      commit = switch == Just cfg.generation || null stale
      prepare = Firewall.prepare (map ((.namespaces) . snd) stale)
      key l = l.here.label ++ "/" ++ l.there.label
      previousPublications = Handoff.previousPublications ns
  faults <- newIORef M.empty
  applied <- readSaved 1 (runtime </> "applied.json")
  let stagingPaths = [(old.namespaces, l) | (_, old) <- stale, applied /= Just cfg.generation, l <- previousPublications old.namespaces]
      outstanding = fmap (nub . concat) . forM stale $ \(_, old) -> do
        live <- fromMaybe (previousPublications old.namespaces) <$> observe faults "conntrack" (Handoff.draining ns old.namespaces)
        pure [(old.namespaces, l) | l <- live]
  existing <- if null stagingPaths then outstanding else pure []
  let guardsFor = retained ns stagingPaths
      paths = retained guardsFor existing
      scope = case (previous, requested) of
        (Just r, Changed dirty)
          | r.committed,
            r.generation == cfg.generation,
            r.draining == 0,
            null stale,
            applied == Just cfg.generation ->
              -- Devices can move from either host namespace.
              let moved = [d.namespace | d <- cfg.devices, any (flip S.member dirty) [Name "root", Name "physical"]]
               in Changed (S.union dirty (S.fromList moved))
        _ -> Full
      touched name = case scope of
        Full -> True
        Changed dirty -> S.member name dirty
      -- A peer needs its guard and routes rechecked, but its other
      -- links do not fan the scan out through shared hubs such as DNS.
      reused = M.filterWithKey (\name space -> not (touched name || any touched (M.keys space.links))) ns
      names = M.keys (M.difference ns reused)
  mark "plan"
  -- A handoff can release a device or link in another namespace.
  guards <- forResources (if null stale then 8 else 1) names $ \name -> observe faults name.label $ do
    let space = ns M.! name
    ensureNamespace space
    -- Outbound NAT changes during preparation. Preserve the committed
    -- listeners in the receipt until the incoming DNAT switch.
    let receipt = udpReceipt name
        desired = Firewall.publications ns name
    prior <- readSaved 1 (runtime </> receipt)
    let outbound = case prior of
          Nothing -> desired {Firewall.bindings = [], Firewall.reserved = []}
          Just old -> old {Firewall.selectors = desired.selectors, Firewall.clients = desired.clients, Firewall.localUDP = desired.localUDP}
    guarded <- firewall $ prepare guardsFor (map snd existing) name outbound desired M.empty
    when (prior /= Just outbound) $ do
      Handoff.prune space prior outbound
      state receipt outbound
    forM_ stale $ \(_, old) -> Handoff.releaseConflicts cfg old name
    Link.local paths guarded
    forM_ stale $ \(_, old) -> Handoff.releaseLinks ns old.namespaces name
    pure guarded
  mark "guards"
  (devices, absent) <- interfaces cfg (map snd stale) faults guards reused (maybe [] (.devices) previous)
  mark "devices"
  let pairs = [link | name <- names, link <- connections paths name, link.here < link.there, touched link.here || touched link.there]
  -- Each pair owns distinct devices. Snapshot once per namespace after
  -- device moves, then let routing observe the links after all pairs finish.
  ends <- forResources 8 (M.keys guards) $ \name ->
    observe faults (name.label ++ "/links") $
      (guards M.! name,,) <$> inspect (paths M.! name) <*> neighbours (paths M.! name)
  mark "inspect"
  wired <- fmap concat . pooledForConcurrentlyN 8 pairs $ \l -> case (M.lookup l.here ends, M.lookup l.there ends) of
    (Just a, Just b) -> do
      ok <- observe faults (key l) (Link.connect paths a b l)
      pure (if isJust ok then [l, reverseLink l] else [])
    _ -> pure []
  mark "links"
  routed <- forResources 8 (M.keys guards) $ \name -> observe faults (name.label ++ "/routes") $ do
    Routing.install paths name
    pure (guards M.! name)
  mark "routing"
  -- An interrupted peer dump or a disappearing route must not hold up
  -- publication and handoff. Preserve faults across unrelated partial scans.
  let prior = case scope of
        Full -> M.empty
        Changed _ -> fromMaybe M.empty (previous >>= (.wireguardMTUErrors))
  mtuFaults <- newIORef prior
  let observeMTU resource action = do
        result <- observe mtuFaults resource action
        when (M.member resource prior && isJust result) $
          atomicModifyIORef' mtuFaults (\m -> (M.delete resource m, ()))
        pure result
  valid <- if cfg.connectivity then observeMTU "connectivity" (Connectivity.refresh source) else Nothing <$ Connectivity.forget source
  selections <- Connectivity.latest source
  listed <- if cfg.connectivity then observeMTU "announced" Announced.interfaces else pure (Just M.empty)
  let followed = cfg {Config.namespaces = M.union ns (M.map fst announced), Config.wireguardMTU = cfg.wireguardMTU ++ map snd (M.elems announced)}
      announced = fromMaybe M.empty listed
  settled <- MTU.reconcile mtu observeMTU followed selections touched (M.map (\(_, ds, _) -> ds) ends)
  when (settled && isJust listed && valid == Just True) (Connectivity.acknowledge source)
  progress <- if cfg.connectivity then Just <$> Connectivity.progress source settled else pure Nothing
  mark "wireguardMTU"
  let active = M.union reused (M.intersection ns routed)
      checked = S.fromList [(l.here, l.there) | l <- wired]
      good =
        [ (here, there)
        | (here, space) <- M.toList active,
          there <- M.keys space.links,
          M.member there active,
          not (touched here || touched there) || S.member (here, there) checked
        ]
  (blocked, blockedSpaces) <- requirements cfg active good absent
  mark "readiness"
  -- After a boot no earlier publications serve clients. A receiver that is
  -- not ready then holds back only its own, until they have opened once.
  let booting = null stale && isNothing applied
  opened <- if booting then fromMaybe M.empty <$> readSaved 1 (runtime </> "opened.json") else pure M.empty
  published <- forResources 8 [name | commit, name <- M.keys routed] $ \name -> do
    let ready peer = M.member peer active && not (any (\d -> d.namespace == peer && d.required) absent)
        -- Publications can be declared on the namespace itself, without
        -- identifying which member owns the listening socket.
        connected l = null (deferred l.remote) || ((l.here, l.there) `elem` good && ready l.there && l.there `notElem` blockedSpaces)
        waiting = [l.there | l <- connections ns name, not (connected l)]
        closed = waiting \\ M.findWithDefault [] name opened
        withhold = M.adjust (\s -> s {links = M.adjust (\e -> e {publish = []}) name s.links})
    if not (ready name && (booting || null waiting))
      then pure Nothing
      else observe faults (name.label ++ "/publish") $ do
        firewall (Firewall.publish (foldr withhold ns closed) (routed M.! name))
        -- Draining TCP links may keep the journal for hours. Apply each
        -- UDP handoff once, or a scan would evict the new sessions too.
        let live = Firewall.publications ns name
            receipt = udpReceipt name
        oldPolicy <- readSaved 1 (runtime </> receipt)
        when (oldPolicy /= Just live) $ do
          Handoff.prune (ns M.! name) oldPolicy live
          state receipt live
        pure (map (.there) (connections ns name) \\ closed)
  let open = M.union published opened
  when (booting && open /= opened) (state "opened.json" open)
  mark "publish"
  -- A client can connect until the publisher replaces DNAT. Sample
  -- conntrack after that transaction, before retiring either endpoint.
  drains <- if commit && not (null stagingPaths) then outstanding else pure existing
  successful <- M.null <$> readIORef faults
  when (commit && successful && null blocked) $ do
    when (guardsFor /= ns) $ pooledForConcurrentlyN_ 8 names $ \name -> void . observe faults (name.label ++ "/finish") $ do
      let live = Firewall.publications ns name
      Handoff.withdraw guardsFor ns name (firewall . prepare ns (map snd drains) name live live)
      let final = retained ns drains
      Routing.install final name
    finished <- M.null <$> readIORef faults
    when (finished && applied /= Just cfg.generation) (state "applied.json" cfg.generation)
    let root = Name "root"
        forwards f l = any ((== f) . family . network . (.destination)) l.remote.routes || any (permits f) l.remote.publish || not (null (attachedSources l.local f))
        needed f = any (forwards f) (connections ns root) || any (\(_, l) -> l.there == root && any (permits f) l.local.publish) drains
    when finished $ forM_ [(V4, "idr-network-forwarding"), (V6, "idr-network-forwarding6")] $ \(f, unit) ->
      unless (needed f) $ void . observe faults unit $ do
        managed <- doesFileExist ("/run" </> unit </> "previous.conf")
        when managed (callChild "systemctl" ["--no-block", "--job-mode=fail", "stop", unit ++ ".service"])
    when finished $ forM_ stale $ \(path, old) -> void . observe faults ("retire/" ++ old.generation) $ do
      cleaned <- MTU.retire observeMTU (Just cfg) old
      Handoff.retire (Just cfg) old (map snd drains)
      unless (any ((== old.namespaces) . fst) drains) $ do
        forM_ (M.keys (M.difference old.namespaces ns)) $ \name ->
          File.removeIfExists (runtime </> udpReceipt name)
        when cleaned (File.removeIfExists path)
  errors <- readIORef faults
  mtuErrors <- readIORef mtuFaults
  mark "retire"
  end <- getMonotonicTime
  times <- samples
  let kind = if scope == Full then "full" else if null names then "unchanged" else "partial"
  stats <- Perf.record (previous >>= (.performance)) notices trigger kind (end - started) times
  work <- MTU.stats mtu
  let count = maybe 0 (.reconciliations) previous + 1
      failures = maybe 0 (.failures) previous + if null errors then 0 else 1
      complete = commit && null errors && null blocked
      missing = [d.namespace.label ++ "/" ++ d.nic.device | d <- absent]
      report = Report cfg.generation (M.keys active) (Just names) (length good `div` 2) devices missing blocked errors (length drains) complete started (end - started) count (Just stats) (Just work) (Just mtuErrors) progress failures
      tags = [("trigger", trigger), ("scope", kind), ("namespaces", show (length names)), ("links", show (length pairs))]
  Perf.enqueue "reconcile" count (end - started) (not (failure report)) tags times
  pure (report, cfg, scope == Full)

-- Change notifications coalesce while a pass runs. A complete scan also
-- runs periodically and after a lost subscription or an interrupted pass.
serve :: IO ()
serve = do
  limitDescriptors
  directory <- lookupEnv "CREDENTIALS_DIRECTORY"
  workspaceId <- case directory of
    Nothing -> pure Nothing
    Just dir -> File.optionalFile $ do
      workspace <- B.unpack . B.strip <$> BS.readFile (dir </> "idr.workspace-id")
      unless (length workspace == 8 && all isHexDigit workspace) $ fail "Invalid workspace ID"
      pure (read ("0x" ++ take 4 workspace), read ("0x" ++ drop 4 workspace))
  mapM_ (createDirectoryIfMissing True) [runtime, staging, readyDir]
  -- ip link can move an endpoint back into root by passing the
  -- namespace pin from inside the other namespace.
  let root = runtime </> "root"
  pinned <- NS.available (NS.Pin root "")
  unless pinned $ do
    File.touch root
    callChild "mount" ["--bind", "/proc/self/ns/net", root]
  pending <- newTVarIO Nothing
  notices <- newTVarIO M.empty
  let notify name event = do
        atomically (modifyTVar' notices (M.insertWith (+) (show event) (1 :: Int)))
        case event of
          Watch.OtherTable -> pure ()
          Watch.Resync -> wake Full
          _ -> wake (Changed (S.singleton name))
      wake scan = atomically (modifyTVar' pending (Just . maybe scan (mergeScan scan)))
  -- Even a no-op switch needs a fresh acknowledgement for its generation.
  void (installHandler sigHUP (Catch (wake (Changed S.empty))) Nothing)
  watches <- newIORef M.empty
  source <- Connectivity.newSource
  follower <- newIORef Nothing
  let pinIdentity path = File.optionalFile (fileID <$> getFileStatus path)
      -- A pin may have been replaced without notifying the old socket.
      valid ((_, path, _, inode), worker) = do
        live <- poll worker
        same <- pinIdentity path
        pure (isNothing live && isJust inode && same == inode)
      refresh cfg = do
        old <- readIORef watches
        wanted <- forM (M.toList cfg.namespaces) $ \(name, space) ->
          (name,space.path,Firewall.tableNames space,) <$> pinIdentity space.path
        forM_ (M.toList old) $ \(key, worker) -> unless (elem key wanted) (cancel worker)
        new <- forResources 1 wanted $ \key@(name, path, tables, _) -> do
          let start = Just <$> async (Watch.watch path tables (notify name))
          case M.lookup key old of
            Nothing -> start
            Just a ->
              poll a >>= \case
                Nothing -> pure (Just a)
                Just (Left err) -> logEvent "monitor" (path ++ ": " ++ describe err) >> start
                _ -> start
        writeIORef watches new
        following <- readIORef follower
        running <- maybe (pure False) (fmap isNothing . poll) following
        unless (running == cfg.connectivity) $ do
          mapM_ cancel following
          let published = do
                atomically (modifyTVar' notices (M.insertWith (+) "Connectivity" 1))
                wake (Changed S.empty)
              announced which = do
                atomically (modifyTVar' notices (M.insertWith (+) "WireGuard" 1))
                wake (maybe Full (Changed . S.singleton) which)
              -- Without notifications, periodic scans still read the files.
              follow = trySync (concurrently_ (Connectivity.watch published) (Announced.watch announced)) >>= either (logEvent "monitor" . describe) pure
          next <- if cfg.connectivity then Just <$> async follow else pure Nothing
          writeIORef follower next
      loop mtu previous deadline trigger requested = do
        result <- trySync $ do
          watching <- and <$> (readIORef watches >>= mapM valid . M.toList)
          counts <- readTVarIO notices
          (current, cfg, full) <- reconcile mtu source workspaceId previous counts trigger (if watching then requested else Full)
          state "status.json" current
          let summary r = (r.generation, r.committed, r.pending, r.blocked, r.errors, r.wireguardMTUErrors, r.draining)
          when (fmap summary previous /= Just (summary current)) (logEvent "reconcile" current)
          when ((previous >>= (.connectivity)) /= current.connectivity) (logEvent "connectivity" current.connectivity)
          when full (refresh cfg)
          now <- getMonotonicTime
          -- An event must never postpone the periodic full scan.
          let due
                | unfinished current = now + fromIntegral (min 5 cfg.interval)
                | full = now + fromIntegral cfg.interval
                | otherwise = deadline
          pure (current, due)
        (saved, due) <- case result of
          Right ok -> pure ok
          Left err -> do
            logEvent "failure" (describe err)
            let failed = Report "" [] Nothing 0 [] [] [] (M.singleton "daemon" (describe err)) 0 False 0 0 (maybe 0 (.reconciliations) previous + 1) (previous >>= (.performance)) (previous >>= (.wireguardMTU)) (previous >>= (.wireguardMTUErrors)) (previous >>= (.connectivity)) (maybe 0 (.failures) previous + 1)
            state "status.json" failed
            now <- getMonotonicTime
            pure (failed, now + 5)
        unless (isJust previous) $ void notifyReady
        now <- getMonotonicTime
        void (timeout (max 0 (ceiling ((due - now) * 1000000))) (atomically (readTVar pending >>= check . isJust)))
        threadDelay 250000
        next <- atomically (stateTVar pending (\v -> (fromMaybe Full v, Nothing)))
        start <- getMonotonicTime
        let reason
              | start >= due = if unfinished saved then "retry" else "timer"
              | next == Full = "resync"
              | next == Changed S.empty = "request"
              | otherwise = "notification"
        loop mtu (Just saved) due reason (if start >= due then Full else next)
  MTU.withTracker (wake . Changed . S.singleton) $ \mtu ->
    loop mtu Nothing 0 "startup" Full `finally` ((readIORef watches >>= mapM_ cancel) `finally` (readIORef follower >>= mapM_ cancel))

currentStatus :: IO Report
currentStatus = readSaved 1 statusFile >>= maybe (fail "Network daemon has no status") pure

status :: IO ()
status = do
  desired <- trySync (readJson configFile :: IO Config)
  report <- currentStatus
  let namespace name s =
        object
          [ "name" .= name,
            "path" .= s.path,
            "ipv6" .= show s.ipv6,
            "ipv4" .= fmap show s.ipv4,
            "links" .= M.map (.nic) s.links
          ]
  let fields = case desired of
        Left err -> ["configurationError" .= describe err]
        Right cfg -> ["desired" .= cfg.generation, "namespaces" .= M.mapWithKey namespace cfg.namespaces]
  BL.putStrLn (encode (object (("observed" .= report) : fields)))

-- Wait in the unit so networkd and unrelated services can start while a
-- required device or its static address is still appearing.
waitForUnit :: String -> Int -> IO ()
waitForUnit unit seconds = do
  let wait = do
        ready <- readSaved 1 (readyDir </> unit)
        desired <- readJson configFile :: IO Config
        unless (ready == Just desired.generation) (threadDelay 100000 >> wait)
  timeout (seconds * 1000000) wait >>= \case
    Just () -> pure ()
    Nothing -> fail ("Network prerequisites missing for " ++ unit ++ ". Check idr-network status.")

request :: Bool -> Int -> IO ()
request commit seconds = do
  began <- getMonotonicTime
  result <- trySync (requestAndWait commit seconds)
  measured <- trySync (Perf.deployment (if commit then "commit" else "prepare") began (either (const False) (const True) result))
  either (logLine . describe) pure measured
  either (fail . describe) pure result

requestAndWait :: Bool -> Int -> IO ()
requestAndWait commit seconds = do
  cfg <- readJson configFile :: IO Config
  when commit (state "switch.json" cfg.generation)
  requested <- getMonotonicTime
  callChild "systemctl" ["kill", "--kill-whom=main", "--signal=HUP", "idr-networkd.service"]
  let wait = do
        observed <- readSaved 1 statusFile
        case observed of
          Just (r :: Report)
            | r.started >= requested && r.generation == cfg.generation && (not commit || (r.committed && not (failure r))) -> pure ()
          _ -> threadDelay 200000 >> wait
  timeout (seconds * 1000000) wait >>= \case
    Just () -> pure ()
    Nothing -> status >> fail ("Network configuration did not converge: " ++ cfg.generation)

metrics :: FilePath -> IO ()
metrics file = do
  config <- trySync (readJson configFile :: IO Config)
  s <- currentStatus
  let ok = either (const False) (\cfg -> cfg.generation == s.generation) config && s.committed && not (failure s)
      values =
        [ ("converged", if ok then "1" else "0"),
          ("reconciliations_total", show s.reconciliations),
          ("failures_total", show s.failures),
          ("reconcile_seconds", show s.duration),
          ("namespaces", show (length s.observed)),
          ("links", show s.linkCount),
          ("draining_links", show s.draining),
          ("devices", show (length s.devices)),
          ("pending_devices", show (length s.pending)),
          ("blocked", show (length s.blocked))
        ]
  waits <- Perf.deploymentMetrics
  extra <- either (const (pure [])) Metrics.collect config
  dest <- File.privateFile file
  let general = ["idr_network_" ++ metric ++ " " ++ val | (metric, val) <- values]
      phases = maybe [] Perf.render s.performance
      mtu = maybe [] (MTU.metrics s.wireguardMTUErrors) s.wireguardMTU
  File.write File.Atomic (Just 0o644) dest (B.pack (unlines (general ++ phases ++ mtu ++ waits ++ extra)))
  Perf.flush
