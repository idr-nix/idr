{-# LANGUAGE DeriveGeneric #-}

-- Exclusive, time-bounded ownership of a workload's packet paths. All
-- mutations run under netd's per-workload lock. systemd starts the service
-- only after both the kernel permits and the marker exist.
module IDR.Mesh.Singleton (grant, surrender, awaitStop, expire, monitor, withdraw, marker) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, when)
import Data.Aeson (FromJSON (parseJSON), ToJSON)
import Data.ByteString.Char8 qualified as BS
import Data.List (isSuffixOf, partition)
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime, utcTimeToPOSIXSeconds)
import GHC.Generics (Generic)
import IDR.Common.Process (callChild, tryChild)
import IDR.Common.Readiness qualified as Health
import IDR.Common.State (Held (..), readHeld)
import IDR.Mesh.Common (atomicWritePrivate, describe, encodeState, optionalFile, removeIfExists, trySync)
import IDR.Mesh.Duration (bootMicros)
import IDR.Mesh.Identity (meshAddress, singletonInstance)
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Netns qualified as Netns
import System.Directory (getModificationTime)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (readSymbolicLink)
import System.Timeout (timeout)
import Text.Read (readMaybe)

-- A closed epoch is recorded even if its last request raced a disconnect.
-- A delayed grant from that registration can never reopen the gate.
data Ownership = Ownership
  { epoch :: Integer,
    deadline :: Maybe Integer,
    unhealthySince :: Maybe Integer,
    host :: Maybe String,
    address :: Maybe String,
    members :: [String]
  }
  deriving (Generic)

instance FromJSON Ownership

instance ToJSON Ownership

marker, state :: NS.Workload -> FilePath
marker ns = Netd.appliedDirectory (NS.serviceName ns) </> "active"
state ns = Netd.appliedDirectory (NS.serviceName ns) </> "singleton.json"

readStateOf :: NS.Workload -> IO (Maybe Ownership)
readStateOf ns = do
  previous <- readHeld 1 parseJSON (state ns)
  case previous of
    Absent -> pure Nothing
    Held owner -> pure (Just owner)
    Unusable reason -> fail ("Unreadable singleton fence state: " ++ reason)

save :: NS.Workload -> Ownership -> IO ()
save ns = atomicWritePrivate (state ns) . encodeState 1

target :: NS.Workload -> String
target ns = "idr-mesh-active@" ++ NS.serviceName ns ++ ".target"

-- Check the absolute deadline as well as a relative timeout on membership
-- in the set. Even delaying nft's process after constructing the batch
-- cannot turn an expired grant into a fresh one. The absolute time nft
-- takes as an integer is seconds since the epoch.
install :: NS.Workload -> Maybe String -> Maybe Integer -> IO ()
install ns onHost end = do
  let pin = NS.Pinned ns
  present <- NS.available pin
  let inner = change (Just pin) "idr_singleton"
      outer = mapM_ (change Nothing) onHost
  case end of
    Just _ -> inner >> outer
    Nothing -> do
      -- Each path can still be fenced when a deployment has already
      -- removed the other table. A failure still prevents early release.
      closed <- trySync outer
      when present inner
      either (fail . describe) pure closed
  where
    change namespace table = do
      rules <- case end of
        Nothing -> pure []
        Just until' -> do
          wall <- getPOSIXTime
          now <- bootMicros
          let remaining = until' - now
              ms = remaining `div` 1000
              expires = floor (wall + fromRational (toRational remaining / 1000000)) :: Integer
          unless (remaining > 1000000 && remaining <= 6000000) $
            fail "Stale singleton lease confirmation"
          pure
            [ "add rule inet " ++ table ++ " deadline meta time >= " ++ show expires ++ " drop",
              "add element inet " ++ table ++ " permit { ipv4 timeout " ++ show ms ++ "ms, ipv6 timeout " ++ show ms ++ "ms }"
            ]
      let batch = unlines (["flush set inet " ++ table ++ " permit", "flush chain inet " ++ table ++ " deadline"] ++ rules)
          args = ["--file", "-"]
      (status, _, err) <- maybe (tryChild "nft" args batch) (\pin -> NS.tryRun pin ("nft" : args) batch) namespace
      unless (status == ExitSuccess) $ fail ("Could not apply the singleton lease to " ++ table ++ ": " ++ err)

-- All processes from an earlier activation must have exited before a new
-- registration on this host can reconnect to a shared state store.
allStates :: [String] -> [String] -> IO Bool
allStates acceptable units = do
  -- A template can have zero or more loaded instances. Query them separately
  -- so their states cannot mask a missing result for a named unit.
  let (templates, named) = partition ("@" `isSuffixOf`) units
  idle <- check named $ \status states -> status `elem` [ExitSuccess, ExitFailure 4] && length states == length named
  if idle
    then check (map (++ "*") templates) (\status _ -> status == ExitSuccess)
    else pure False
  where
    check [] _ = pure True
    check names complete = do
      (status, output, _) <- tryChild "systemctl" (["show", "--property=ActiveState", "--value", "--"] ++ map (++ ".service") names) ""
      let states = words output
      pure (complete status states && all (`elem` acceptable) states)

stopped :: [String] -> IO Bool
stopped = allStates ["inactive", "failed"]

-- The workload's readiness file, or else its own health checks, as they
-- passed for its running invocation. systemd's link to that invocation is
-- read, not asked for: each lease confirmation has to finish well within its
-- deadline also while systemd is busy. A fresh report from that invocation
-- means its process runs.
healthy :: NS.Workload -> Inventory.Service -> Inventory.Singleton -> IO Bool
healthy ns service cfg = case Inventory.readyFile cfg of
  Nothing
    | Inventory.healthChecked service -> do
        let name = NS.serviceName ns
        running <- optionalFile (readSymbolicLink ("/run/systemd/units/invocation:" ++ name ++ ".service"))
        case running of
          Just ident -> maybe False Health.ready <$> Health.readReadiness name (T.pack ident)
          Nothing -> pure False
    | otherwise -> pure True
  Just file -> do
    modified <- optionalFile (getModificationTime file)
    now <- getPOSIXTime
    let age at = now - utcTimeToPOSIXSeconds at
        fresh at = maybe True (\limit -> age at >= -1 && age at <= fromInteger limit) (Inventory.readyMaxAgeSeconds cfg)
    pure (maybe False fresh modified)

grant :: NS.Workload -> Inventory.Service -> Inventory.Singleton -> Integer -> Integer -> IO ()
grant ns service cfg generation until' = do
  now <- bootMicros
  unless (generation > 0 && generation <= now && until' > now) $ fail "Invalid singleton grant"
  previous <- readStateOf ns
  forM_ previous $ \p -> do
    when (generation < epoch p || (generation == epoch p && deadline p == Nothing)) $
      fail "Superseded singleton grant"
    -- An agent crash can leave its old marker behind. Before handing the
    -- local target a different registration, fence it and let it finish.
    when (epoch p < generation && isJust (deadline p)) $ do
      close ns p
      fail "Closing previous singleton registration"
    when (epoch p < generation) $ do
      idle <- stopped (members p)
      unless idle $ fail "Previous singleton services are still stopping"
  let active = previous >>= \p -> if epoch p == generation then Just p else Nothing
      healthyBefore = active >>= unhealthySince
  ready <- healthy ns service cfg
  let missing = if ready then Nothing else Just (fromMaybe now healthyBefore)
  when (any (\since -> now - since > Inventory.healthTimeoutSeconds cfg * 1000000) missing) $
    fail "Singleton service exceeded its readiness timeout"
  let prefix = Inventory.ipv6Prefix service
      ident = Inventory.id service
      fixed = T.unpack (meshAddress prefix ident singletonInstance)
      owner = Ownership generation (Just until') missing (Inventory.hostTable cfg) (Just fixed) (Inventory.units cfg)
  -- Save the intent before touching either packet path, so a failed first
  -- activation still leaves both tables available to the release operation.
  save ns owner
  unless (isJust active) $ Netns.configureAddress ns ident prefix singletonInstance
  install ns (host owner) (Just until')
  atomicWritePrivate (marker ns) (BS.pack (show until'))
  unless (isJust active) $ callChild "systemctl" ["start", "--no-block", target ns]

close :: NS.Workload -> Ownership -> IO ()
close ns p = do
  removeIfExists (marker ns)
  -- Start stopping even when one of the tables is already gone during a
  -- deployment. A stop need not wait for a dependency that calls netd.
  (status, _, message) <- tryChild "systemctl" ["stop", "--no-block", target ns] ""
  unless (status `elem` [ExitSuccess, ExitFailure 5]) $ fail message
  fenced <- trySync (install ns (host p) Nothing)
  let pin = NS.Pinned ns
  exists <- NS.available pin
  when exists $ forM_ (address p) $ \ip -> do
    let cidr = ip ++ "/128"
    configured <- Netns.hasAddress pin (T.pack ip)
    when configured $ NS.run pin ["ip", "-6", "address", "del", cidr, "dev", "idr-mesh"]
  -- A disappearance of the host table cannot count as an acknowledgment
  -- while its IKE unit still runs. Until all old units stop, its agent
  -- leaves the etcd lease to expire.
  case fenced of
    Left err -> do
      idle <- stopped (members p)
      unless idle (fail (describe err))
    Right () -> pure ()
  save ns p {deadline = Nothing, unhealthySince = Nothing}

surrender :: NS.Workload -> Integer -> IO [String]
surrender ns generation = do
  owned <- readStateOf ns
  case owned of
    Just p -> do
      when (generation < epoch p) $ fail "Superseded singleton release"
      if isJust (deadline p)
        then close ns p {epoch = generation}
        else when (generation > epoch p) (save ns p {epoch = generation})
      -- Even a grant already closed by the expiry monitor may still have
      -- units in ExecStop. Their recorded names survive closure.
      pure (members p)
    -- A release may be served before the first pending grant.
    Nothing -> [] <$ save ns (Ownership generation Nothing Nothing Nothing Nothing [])

-- Poll outside netd's per-workload lock: an ExecStop or its dependencies
-- can need that lock. A failed stop may leave a host resource attached.
-- Without confirmation the registrar lets its etcd lease expire.
awaitStop :: [String] -> IO ()
awaitStop units = do
  let wait = do
        inactive <- allStates ["inactive"] units
        unless inactive (threadDelay 100000 >> wait)
  confirmed <- timeout 3000000 wait
  unless (isJust confirmed) $ fail "Singleton member units did not stop cleanly before release"

-- On namespace removal the host IKE gate also has to be closed.
withdraw :: NS.Workload -> IO ()
withdraw ns = readStateOf ns >>= mapM_ (\p -> when (isJust (deadline p)) (close ns p))

expire :: NS.Workload -> IO ()
expire ns = do
  now <- bootMicros
  owned <- readStateOf ns
  forM_ owned $ \p -> when (any (<= now) (deadline p)) (close ns p)

-- The kernel already drops packets if the agent or this monitor stalls.
-- This root service stops the local writers too when the agent disappears.
monitor :: NS.Workload -> IO ()
monitor ns = do
  written <- optionalFile (readFile (marker ns))
  case written >>= readMaybe of
    Nothing -> pure ()
    Just until' -> do
      now <- bootMicros
      if until' <= now
        then Netd.request (Netd.Expire ns) >> threadDelay 200000
        else threadDelay (fromInteger (min (until' - now) 1000000))
      monitor ns
