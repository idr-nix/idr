module Main (main) where

import Control.Monad (filterM, forM_, unless, void, when)
import Data.ByteString.Char8 qualified as B
import Data.List (nub, (\\))
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as S
import Devices
import Grants
import IDR.Common.File (removeIfExists)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, trySync)
import IDR.Common.State (encodeState)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesFileExist)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitFailure)
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath ((</>))
import System.Process (callProcess, readProcess, readProcessWithExitCode)
import Types

control :: [String] -> IO ()
control = callProcess "systemctl"

running :: String -> IO Bool
running unit = do
  (code, _, _) <- readProcessWithExitCode "systemctl" ["is-active", "--quiet", unit ++ ".service"] ""
  pure (code == ExitSuccess)

-- A timer or socket may never have requested its helper. Only retry a
-- blocked start when systemd actually tested the unit's assertions.
blockedStart :: String -> IO Bool
blockedStart unit = do
  authorized <- doesFileExist (readyPath unit)
  if authorized
    then pure False
    else do
      fields <- lines <$> readProcess "systemctl" ["show", "-p", "AssertResult,AssertTimestampMonotonic", unit ++ ".service"] ""
      pure ("AssertResult=no" `elem` fields && "AssertTimestampMonotonic=0" `notElem` fields)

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

-- A changed owner, address, or set of participants withdraws the old
-- grant even if the logical device name survives.
withdrawing :: Receipt -> Plan -> [Access]
withdrawing old plan =
  nub
    [ node
    | (key, d) <- M.toList old.plan,
      not (null d.consumers),
      (identity <$> M.lookup key plan) /= Just (identity d),
      node <- M.findWithDefault [] key old.access,
      node.path `notElem` ["/dev/vfio/vfio", "/dev/iommu"]
    ]
  where
    identity d = (d.owner, d.address, d.driver, d.bindOnlyDevices, d.consumers, d.deviceNodes)

preflight :: Plan -> IO ()
preflight plan = forM_ (M.toList plan) $ \(key, d) -> do
  status <- inspect plan d
  case status of
    Missing | d.required -> fail (key ++ ": required PCI function absent")
    Mismatch -> fail (key ++ ": unexpected vendor or device ID")
    Blocked reason -> fail (key ++ ": " ++ reason)
    _ -> pure ()

metrics :: Plan -> Inventory -> Bool -> IO ()
metrics plan inventory success = do
  let bit True = " 1\n"
      bit False = " 0\n"
      report key d =
        let status = M.lookup key inventory
            readyNow = case status of Just (Available _) -> True; _ -> False
            metric name value = "idr_pci_device_" ++ name ++ "{device=" ++ show key ++ ",owner=" ++ show d.owner ++ ",driver=" ++ show (if passthrough d then "vfio-pci" else "host" :: String) ++ "}" ++ bit value
         in metric "present" (status /= Just Missing)
              ++ metric "identity_match" (status /= Just Mismatch && status /= Just Missing)
              ++ metric "driver_match" (readyNow || (not (passthrough d) && status /= Just Missing))
              ++ metric "ready" readyNow
  void $
    writeChanged (stateDir </> "devices.prom") $
      B.pack $
        "idr_pci_reconciliation_success" ++ bit success ++ concat (M.elems (M.mapWithKey report plan))

retry :: Bool -> IO ()
retry enable = control ["--no-block", if enable then "start" else "stop", "idr-pci-retry.timer"]

recoverable :: Status -> Bool
recoverable Missing = True
recoverable (Incomplete _) = True
recoverable _ = False

drain :: [String] -> IO ()
drain affected = do
  let inventory = "/etc/idr-service-drain.json"
  managed <- doesFileExist inventory
  when (managed && not (null affected)) $
    callProcess "idr-shared-mounts" ("verify" : inventory : map (++ ".service") affected)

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
  active <- filterM running affected
  blocked <- filterM blockedStart [u | u <- incoming, u `notElem` active, u `elem` units old.plan, ready next u]
  let stop = filter losing active
      restartingSet = S.fromList stop `S.union` stopped
      record = next {stopped = restartingSet}
      restart u = ready record u && not (lostOnly u) && (changedMounts old next u || RESTART `elem` changed u)
      restarting = filter restart active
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
  pure (next {stopped = S.filter (not . ready record) restartingSet})

reconcile :: Maybe FilePath -> IO [String]
reconcile source = do
  createDirectoryIfMissing True stateDir
  withFileLock (stateDir </> "lock") Exclusive $ \_ -> do
    -- A concurrent switch can replace /etc while a udev job waits.
    plan <- maybe (pure M.empty) readPlan source
    let retire = not (isJust source)
    old <- fromMaybe (Receipt M.empty M.empty S.empty) <$> load stateFile
    pending <- load pendingFile
    let previous = old : maybe [] pure pending
        claims u = M.filter (any (\c -> c.unit == u) . (.consumers))
    -- Consumers only Want the apply unit so unrelated devices can start.
    -- A rejected transfer must not authorize a start with the old grants.
    forM_ previous $ \r -> when (r.plan /= plan) $
      forM_ (units r.plan) $ \u ->
        when (claims u r.plan /= claims u plan) (removeIfExists (readyPath u))
    releaseCheck (nub (concatMap (\r -> withdrawing r plan) previous))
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
        next = Receipt plan access S.empty
    receipt <- publish old pending next
    void $ writeChanged stateFile (encodeState 1 receipt)
    removeIfExists pendingFile
    removeIfExists binding
    unless retire (retry (any recoverable inventory))
    let matches Mismatch = False
        matches (Blocked _) = False
        matches _ = True
    metrics plan inventory (null requiredMissing && all matches inventory)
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
      when (mode == "reconcile") $ removeIfExists "/run/idr-pci-event"
      trySync (reconcile (Just path)) >>= \case
        Right [] -> pure ()
        Right missing -> fail ("Required PCI devices unavailable: " ++ show missing)
        Left e -> do
          let file = stateDir </> "devices.prom"
          contents <- fromMaybe "" <$> File.readOptionalFile file
          let failure = "idr_pci_reconciliation_success 0"
          void $ writeChanged file (B.unlines (failure : drop 1 (B.lines contents)))
          retry True
          fail (describe e)
    _ -> fail "Expected reserve, preflight, apply, reconcile or retire"
  case result of
    Left e -> putStrLn (describe e) >> exitFailure
    Right () -> pure ()
