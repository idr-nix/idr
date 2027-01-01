module Main (main) where

import Control.Monad (filterM, forM_, unless, void, when)
import Data.ByteString.Char8 qualified as B
import Data.List (isSubsequenceOf, nub, partition, (\\))
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as S
import Devices
import Grants
import IDR.Common.File (removeIfExists)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, trySync)
import IDR.Common.State (encodeState)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesFileExist, removeDirectory)
import System.Environment (getArgs, lookupEnv)
import System.Exit (exitFailure)
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath ((</>))
import System.Process (callProcess, readProcess, readProcessWithExitCode)
import Text.Read (readMaybe)
import Types

control :: [String] -> IO ()
control = callProcess "systemctl"

observe :: String -> [String] -> IO (M.Map String (M.Map String String))
observe _ [] = pure M.empty
observe properties names =
  M.fromList . zip names . blocks . lines
    <$> readProcess "systemctl" (["show", "-p", properties] ++ map (++ ".service") names) ""
  where
    blocks out =
      let (block, rest) = break null out
       in M.fromList (map (fmap (drop 1) . break (== '=')) block) : if null rest then [] else blocks (drop 1 rest)

lockFile :: FilePath
lockFile = stateDir </> "lock"

readyPath :: String -> FilePath
readyPath unit = stateDir </> "ready" </> unit

readPlan :: FilePath -> IO Plan
readPlan path = canonicalizePath path >>= load >>= maybe (fail ("Missing " ++ path)) pure

ready :: Receipt -> String -> Bool
ready r unit =
  and
    [ M.member key r.access || (not d.required && (d.onLoss == CONTINUE || S.notMember unit r.stopped))
    | (key, d) <- M.toList r.plan,
      any (\c -> c.unit == unit) d.consumers
    ]

-- The nodes that no continuing claim grants. A claim continues while its
-- device, owner and consumers stay, whatever its logical name. Several
-- devices can list one node. If another claim still grants the node, its
-- users may keep it open, and only the named units and slices lose it. A unit
-- can lose a node that its slice keeps.
withdrawing :: Receipt -> Plan -> [(Access, Maybe [String])]
withdrawing old plan =
  nub
    [ (node, if null keeping then Nothing else Just (filter (`notElem` retained) (targets d)))
    | (d, node) <- withdrawn,
      node.path `notElem` ["/dev/vfio/vfio", "/dev/iommu"],
      let keeping = [(e, n) | (e, n) <- kept, n.resolved == node.resolved]
          retained = concat [targets e | (e, n) <- keeping, node.mode `isSubsequenceOf` n.mode]
    ]
  where
    (kept, withdrawn) = partition (\(d, node) -> any (continues d node) plan) held
    held = [(d, node) | (key, d) <- M.toList old.plan, not (null d.consumers), node <- M.findWithDefault [] key old.access]
    targets d = concat [[c.target, c.unit ++ ".service"] | c <- d.consumers]
    continues d node next =
      identity d == identity next
        && all (`elem` participants next) (participants d)
        && (passthrough d || any (node.mode `isSubsequenceOf`) (M.lookup node.path next.deviceNodes))
    identity d = (d.owner, d.address, d.driver, d.bindOnlyDevices)
    participants d = [(c.unit, c.target) | c <- d.consumers]

preflight :: Plan -> IO ()
preflight plan = forM_ (M.toList plan) $ \(key, d) -> do
  status <- inspect plan d
  case status of
    Missing | d.required -> fail (key ++ ": required PCI function absent")
    Mismatch -> fail (key ++ ": unexpected vendor or device ID")
    Blocked reason -> fail (key ++ ": " ++ reason)
    _ -> pure ()

-- An optional device may be absent, and one with a host driver may lack its
-- nodes. A present VFIO function must have its IOMMU group and driver.
issue :: Device -> Status -> Maybe String
issue d = \case
  Missing | d.required -> Just "missing"
  Incomplete _ | d.required || passthrough d -> Just "incomplete"
  Mismatch -> Just "identity"
  Blocked _ -> Just "driver"
  _ -> Nothing

metrics :: Plan -> Inventory -> IO ()
metrics plan inventory = do
  let bit True = " 1\n"
      bit False = " 0\n"
      issues = M.mapMaybe id (M.intersectionWith issue plan inventory)
      report key d =
        let status = M.lookup key inventory
            readyNow = case status of Just (Available _) -> True; _ -> False
            labels owner = "device=" ++ show key ++ ",owner=" ++ show owner ++ ",driver=" ++ show (if passthrough d then "vfio-pci" else "host" :: String)
            metric name value = "idr_pci_device_" ++ name ++ "{" ++ labels d.owner ++ "}" ++ bit value
            -- Prometheus drops an empty label, so an operator's label named
            -- owner would pass for the device's. No owner's name has parentheses.
            claimant = if null d.owner then "(unclaimed)" else d.owner
         in metric "present" (status /= Just Missing)
              ++ metric "identity_match" (status /= Just Mismatch && status /= Just Missing)
              ++ metric "driver_match" (readyNow || (not (passthrough d) && status /= Just Missing))
              ++ metric "ready" readyNow
              ++ concat ["idr_pci_device_issue{" ++ labels claimant ++ ",reason=" ++ show reason ++ "} 1\n" | Just reason <- [M.lookup key issues]]
  void $
    writeChanged (stateDir </> "devices.prom") $
      B.pack $
        "idr_pci_reconciliation_success" ++ bit (M.null issues) ++ concat (M.elems (M.mapWithKey report plan))

reportFailure :: IO ()
reportFailure = do
  let file = stateDir </> "devices.prom"
  contents <- fromMaybe "" <$> File.readOptionalFile file
  let failure = "idr_pci_reconciliation_success 0"
      -- Issues of an earlier pass do not explain this failure.
      observed = filter (not . B.isPrefixOf "idr_pci_device_issue{") (drop 1 (B.lines contents))
  void $ writeChanged file (B.unlines (failure : observed))

-- Reports for a unit whose process was killed before it could. A pass that
-- still runs or ended later reports its own result. This takes no lock, as a
-- killed process that is stuck in the kernel can still hold it.
reportKilled :: String -> IO ()
reportKilled unit = do
  let others = filter (/= unit) ["idr-pci-apply", "idr-pci-reconcile"]
  properties <- observe "ActiveState,InactiveExitTimestampMonotonic,ExecMainExitTimestampMonotonic" (unit : others)
  let property name u = M.lookup u properties >>= M.lookup name
      time name u = fromMaybe 0 (property name u >>= readMaybe) :: Integer
      ended = time "ExecMainExitTimestampMonotonic"
      -- Without a main process that ran and exited in this attempt, the
      -- attempt fails only now, after any pass that has ended.
      exited = ended unit > time "InactiveExitTimestampMonotonic" unit
      supersedes u = property "ActiveState" u == Just "activating" || (exited && ended u > ended unit)
  unless (any supersedes others) reportFailure

retry :: Bool -> IO ()
retry enable = control ["--no-block", if enable then "start" else "stop", "idr-pci-retry.timer"]

recoverable :: Status -> Bool
recoverable Missing = True
recoverable (Incomplete _) = True
recoverable _ = False

-- The checks are promised the host's root environment, which this service's
-- sandbox hides. One transient unit runs them all.
drain :: [String] -> IO ()
drain affected = do
  let inventory = "/etc/idr-service-drain.json"
      host = ["--quiet", "--wait", "--pipe", "--collect", "--expand-environment=no", "--setenv=PATH", "--"]
  managed <- doesFileExist inventory
  when (managed && not (null affected)) $
    callProcess "systemd-run" (host ++ ["idr-shared-mounts", "verify", inventory] ++ map (++ ".service") affected)

actions :: Receipt -> Receipt -> String -> [Change]
actions old next unit = [d.onChange | (d, _) <- affected]
  where
    previous = assigned old unit
    current = assigned next unit
    differs peers (d, nodes) = all (\(e, other) -> (d.address, nodes) /= (e.address, other)) peers
    affected = filter (differs previous) current ++ filter (differs current) previous

publish :: Receipt -> Maybe Receipt -> Receipt -> IO Receipt
publish old pending next = do
  let incoming = units next.plan
      affected = nub (units old.plan ++ incoming)
      stopped = S.intersection (old.stopped `S.union` maybe S.empty (.stopped) pending) (S.fromList incoming)
      losing u = any (\(k, d) -> d.onLoss == STOP && M.member k old.access && M.notMember k next.access && any (\c -> c.unit == u) d.consumers) (M.toList next.plan)
      changed u = actions old next u
      lostOnly u =
        let prior = assigned old u
            current = assigned next u
            absent (d, _) = d `elem` M.elems next.plan && d.onLoss == CONTINUE
         in length current < length prior && all (`elem` prior) current && all absent (prior \\ current)
      previous = maybe [old] (\r -> [old, r]) pending
  properties <- observe "ActiveState,AssertResult,AssertTimestampMonotonic,Requires,WantedBy" affected
  let property name u = M.findWithDefault "" name (M.findWithDefault M.empty u properties)
      state = property "ActiveState"
      active = filter ((`elem` ["active", "reloading", "refreshing", "activating"]) . state) affected
      inactive = [u | u <- incoming, u `notElem` active, ready next u]
  -- A timer or socket may never have requested its helper. Only retry a
  -- blocked start when systemd actually tested the unit's assertions.
  refused <- filterM (fmap not . doesFileExist . readyPath) [u | u <- inactive, property "AssertResult" u == "no", property "AssertTimestampMonotonic" u /= "0"]
  let -- systemd fails a start for a refused requirement before it tests the
      -- unit's own assertions, also when its own devices are ready.
      requires found u = any (`elem` map (++ ".service") found) (words (property "Requires" u))
      failed found = case filter (requires found) (inactive \\ found) of
        [] -> found
        more -> failed (found ++ more)
      blocked = [u | u <- failed refused, u `elem` refused || property "WantedBy" u /= ""]
      stop = filter losing active
      restartingSet = S.fromList stop `S.union` stopped
      record = next {stopped = restartingSet}
      -- systemd drops the reload of a unit that is still starting.
      interrupts u = RESTART : [RELOAD | state u == "activating"]
      -- An earlier release gave a process no group for an absent device.
      ungrouped u = or [d.managePermissions && M.notMember key old.access | (key, d) <- M.toList old.plan, any (\c -> c.unit == u) d.consumers]
      outdated u = maybe (ungrouped u) (S.member u) old.deferred || not (lostOnly u) && (changedMounts old next u || any (`elem` interrupts u) (changed u))
      (restarting, deferred) = partition (ready record) (filter outdated active)
  forM_ (nub (concatMap (units . (.plan)) previous ++ affected)) $ \u ->
    unless (u `elem` incoming && ready record u) (removeIfExists (readyPath u))
  drain (stop ++ restarting)
  void $ writeChanged pendingFile (encodeState 1 record)
  unless (null stop) $ control ("stop" : map (++ ".service") stop)
  mapM_ (`revoke` next) previous
  permissions next
  reload <- install (M.unions (map dropins previous)) next
  -- DeviceAllow resolves paths to device numbers when systemd loads
  -- policy. Hotplug can replace the device behind an unchanged path.
  when (reload || isJust pending || fmap (map (.number)) old.access /= fmap (map (.number)) next.access) $ control ["daemon-reload"]
  let action u
        | u `elem` restarting = Just "try-restart"
        | u `notElem` incoming = Nothing
        | S.member u stopped || u `elem` blocked = Just "start"
        | u `elem` active && not (lostOnly u) && RELOAD `elem` changed u = Just "reload"
        | otherwise = Nothing
  -- Starting a consumer can immediately pull in another consumer.
  forM_ incoming $ \u -> when (ready record u) $ void $ writeChanged (readyPath u) ""
  forM_ affected $ \u -> when (ready record u) $
    forM_ (action u) $
      \verb -> control ["--no-block", verb, u ++ ".service"]
  pure (next {stopped = S.filter (not . ready record) restartingSet, deferred = Just (S.fromList deferred)})

reconcile :: Maybe FilePath -> IO [String]
reconcile source = do
  createDirectoryIfMissing True stateDir
  withFileLock lockFile Exclusive $ \_ -> do
    -- A concurrent switch can replace /etc while a udev job waits.
    plan <- maybe (pure M.empty) readPlan source
    let retire = not (isJust source)
    old <- fromMaybe (Receipt M.empty M.empty S.empty Nothing) <$> load stateFile
    pending <- load pendingFile
    let previous = old : maybe [] pure pending
        claims u = M.filter (any (\c -> c.unit == u) . (.consumers))
    -- Consumers only Want the apply unit so unrelated devices can start.
    -- A rejected transfer must not authorize a start with the old grants.
    forM_ previous $ \r -> when (r.plan /= plan) $
      forM_ (units r.plan) $ \u ->
        when (claims u r.plan /= claims u plan) (removeIfExists (readyPath u))
    -- A device grants none of its nodes while one that a change added is missing.
    -- Refuse this before a function returns to its host driver, as only a reboot
    -- reserves it again.
    added <- prepare False (M.filter (\d -> d `notElem` M.elems old.plan && not (passthrough d)) plan)
    let granted = plan `M.difference` M.filter (\case Incomplete _ -> True; _ -> False) added
    releaseCheck (nub (concatMap (`withdrawing` granted) previous))
    mapM_ (\r -> restore r.plan plan) previous
    -- Remember the driver assignments before probing the first function.
    -- On retry a removed assignment must still return to its host driver.
    let binding = stateDir </> "binding.json"
    unfinished <- load binding
    forM_ unfinished (`restore` plan)
    when (plan /= old.plan) $ void $ writeChanged binding (encodeState 1 plan)
    inventory <- prepare False plan
    let access = M.mapMaybe (\case Available ns -> Just ns; _ -> Nothing) inventory
        requiredMissing = [key | (key, d) <- M.toList plan, d.required, not (M.member key access)]
        next = Receipt plan access S.empty Nothing
    receipt <- publish old pending next
    void $ writeChanged stateFile (encodeState 1 receipt)
    removeIfExists pendingFile
    removeIfExists binding
    unless retire (retry (any recoverable inventory))
    metrics plan inventory
    pure requiredMissing

main :: IO ()
main = do
  args <- getArgs
  result <- trySync $ case args of
    ["reserve", path] -> readPlan path >>= void . prepare True
    ["preflight", path] -> readPlan path >>= preflight
    ["retire"] -> do
      (_, out, _) <- readProcessWithExitCode "systemctl" ["is-system-running"] ""
      unless ("stopping" `elem` words out) (void (reconcile Nothing))
    [mode, path] | mode `elem` ["apply", "reconcile"] -> do
      when (mode == "reconcile") $ void $ File.optionalFile (removeDirectory (stateDir </> "event"))
      trySync (reconcile (Just path)) >>= \case
        Right [] -> pure ()
        Right missing -> fail ("Required PCI devices unavailable: " ++ show missing)
        Left e -> do
          reportFailure
          retry True
          fail (describe e)
    -- As ExecStopPost. After an exit code, the program has already reported.
    ["report", unit] -> do
      outcome <- lookupEnv "SERVICE_RESULT"
      unless (outcome `elem` [Nothing, Just "success", Just "exit-code"]) (reportKilled unit)
    _ -> fail "Expected reserve, preflight, apply, reconcile, report or retire"
  case result of
    Left e -> putStrLn (describe e) >> exitFailure
    Right () -> pure ()
