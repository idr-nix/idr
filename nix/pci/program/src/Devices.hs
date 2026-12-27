module Devices (inspect, prepare, restore, releaseCheck) where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Char (isDigit, toLower)
import Data.List (isPrefixOf, sort, stripPrefix)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.Set qualified as S
import IDR.Common.File (listIfPresent, optionalFile)
import IDR.Common.Log (describe, trySync)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import System.Directory (canonicalizePath, doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath (splitDirectories, takeFileName, (</>))
import System.IO (readFile')
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files
import System.Posix.User (getGroupEntryForName, groupID)
import System.Process (callProcess)
import Types

pci :: String -> FilePath
pci address = "/sys/bus/pci/devices" </> address

driverOf :: String -> IO (Maybe String)
driverOf address = optionalFile $ takeFileName <$> readSymbolicLink (pci address </> "driver")

identity :: Device -> IO Bool
identity d = do
  let matches _ Nothing = pure True
      matches field (Just expected) = do
        found <- words <$> readFile' (pci d.address </> field)
        pure (found == ["0x" ++ map toLower expected])
  (&&) <$> matches "vendor" d.vendorId <*> matches "device" d.deviceId

-- The kernel accepts a PCI bridge with its own driver in a VFIO group, and
-- vfio-pci cannot bind to one.
members :: String -> IO [String]
members address =
  listDirectory (pci address </> "iommu_group/devices")
    >>= filterM (fmap (not . isPrefixOf "0x0604") . readFile' . (</> "class") . pci)

-- A companion may be in a different group. Verify the entire connected
-- set before reserving even one function.
verified :: Plan -> Device -> IO [Device]
verified plan d = visit S.empty [d]
  where
    byAddress = M.fromList [(a, entry) | entry <- M.elems plan, a <- functions entry]
    visit _ [] = pure []
    visit seen (entry : todo)
      | S.member entry.address seen = visit seen todo
      | otherwise = do
          same <- identity entry
          addresses <- concat <$> traverse members (functions entry)
          let peers = catMaybes [M.lookup addr byAddress | addr <- addresses]
              covered = length peers == length addresses && all passthrough peers
              agrees peer = d.owner == peer.owner && sort d.consumers == sort peer.consumers
          unless (Policy.permit same covered (all agrees peers)) $
            fail (entry.address ++ ": verify identity and assign every IOMMU function to the same consumers: " ++ show addresses)
          (entry :) <$> visit (S.insert entry.address seen) (peers ++ todo)

inspect :: Plan -> Device -> IO Status
inspect plan d = do
  present <- and <$> traverse (doesDirectoryExist . pci) (functions d)
  if not present
    then pure Missing
    else do
      same <- identity d
      if not same
        then pure Mismatch
        else
          if passthrough d
            then do
              peers <- verified plan d
              drivers <- traverse driverOf (concatMap functions peers)
              pure $
                if all (`elem` [Nothing, Just "vfio-pci"]) drivers
                  then Available []
                  else Blocked "Host driver active. Deploy the boot configuration and reboot to reserve this device."
            else pure (Available [])

node :: Maybe String -> FilePath -> String -> IO Access
node grant path mode = do
  resolved <- canonicalizePath path
  status <- getFileStatus resolved
  unless ("/dev/" `isPrefixOf` resolved && (isBlockDevice status || isCharacterDevice status)) $
    fail ("Expected a device node under /dev: " ++ path)
  group <- traverse (fmap (fromIntegral . groupID) . getGroupEntryForName) grant
  pure (Access path resolved mode (fromIntegral (specialDeviceID status)) (fromIntegral (fileID status)) group)

waitNode :: FilePath -> Maybe String -> IO Access
waitNode path group = loop (50 :: Int)
  where
    loop n =
      node group path "rw" `catchIOError` \e ->
        if isDoesNotExistError e && n > 0 then threadDelay 20000 >> loop (n - 1) else ioError e

vfio :: Bool -> Plan -> Device -> IO [Access]
vfio early plan d = do
  peers <- verified plan d
  forM_ (functions d) $ \addr -> do
    driver <- driverOf addr
    when (driver == Nothing || driver == Just "vfio-pci") $ do
      let override = pci addr </> "driver_override"
      current <- words <$> readFile' override
      unless (current `elem` [[], ["(null)"], ["vfio-pci"]]) (fail ("Another driver override on " ++ addr))
      unless (current == ["vfio-pci"]) (writeFile override "vfio-pci\n")
      when (not early && driver == Nothing) (writeFile "/sys/bus/pci/drivers_probe" (addr ++ "\n"))
    unless early $ do
      bound <- driverOf addr
      unless (bound == Just "vfio-pci") (fail ("VFIO unavailable for " ++ addr))
  if early
    then pure []
    else do
      let dir = pci d.address
      group <- takeFileName <$> readSymbolicLink (dir </> "iommu_group")
      names <- members d.address
      gid <- case [peer.gid | peer <- peers, peer.address `elem` names] of
        [] -> fail ("IOMMU group changed during preparation of " ++ d.address)
        groups -> pure (minimum groups)
      control <- waitNode "/dev/vfio/vfio" Nothing
      device <- waitNode ("/dev/vfio" </> group) (Just gid)
      children <- listIfPresent (dir </> "vfio-dev")
      modern <- forM children $ \name -> waitNode ("/dev/vfio/devices" </> name) (Just gid)
      hasIommufd <- doesFileExist "/dev/iommu"
      extra <- if hasIommufd && not (null modern) then (: []) <$> waitNode "/dev/iommu" Nothing else pure []
      pure (control : device : modern ++ extra)

prepare :: Bool -> Plan -> IO Inventory
prepare early plan = do
  when (not early && any passthrough plan) (callProcess "modprobe" ["vfio-pci"])
  M.traverseWithKey
    ( \key d -> do
        result <-
          trySync $
            inspect plan d >>= \case
              Available _ | passthrough d -> Available <$> vfio early plan d
              Available _ | not early -> do
                let grant = if d.managePermissions then Just d.gid else Nothing
                Available <$> traverse (uncurry (node grant)) (M.toList d.deviceNodes)
              other -> pure other
        let status = either (Incomplete . describe) id result
        case status of
          Available _ -> pure ()
          _ -> putStrLn (key ++ ": " ++ show status)
        pure status
    )
    plan

-- Opening a device survives both chmod and cgroup revocation. Without a list
-- of units and slices, no process may hold the node.
releaseCheck :: [(Access, Maybe [String])] -> IO ()
releaseCheck [] = pure ()
releaseCheck nodes = do
  let device file = do
        status <-
          optionalFile (getFileStatus file) `catchIOError` \e ->
            -- A FUSE mount of another user refuses even root.
            optionalFile (readSymbolicLink file) >>= \case
              Just target | "/dev/" `isPrefixOf` target -> ioError e
              _ -> pure Nothing
        pure $ case status of
          Just s | isCharacterDevice s || isBlockDevice s -> Just (fromIntegral (specialDeviceID s))
          _ -> Nothing
  pids <- filter (all isDigit) <$> listDirectory "/proc"
  forM_ pids $ \pid -> do
    let dir = "/proc" </> pid </> "fd"
    fds <- listIfPresent dir
    open <- catMaybes <$> traverse (device . (dir </>)) fds
    let losers = [names | (n, names) <- nodes, n.number `elem` open]
    unless (null losers) $ do
      cgroup <-
        readFile' ("/proc" </> pid </> "cgroup") `catchIOError` \e ->
          if isDoesNotExistError e then pure "" else ioError e
      -- systemd prefixes a name that could clash with a kernel file, such as
      -- io.service, with an underscore.
      let unescaped name = fromMaybe name (stripPrefix "_" name)
          within = map unescaped (concatMap splitDirectories (lines cgroup))
      when (any (maybe True (any (`elem` within))) losers) $
        fail ("Device still open by PID " ++ pid ++ ". Drain the previous owner.")

restore :: Plan -> Plan -> IO ()
restore old desired = forM_ removed $ \addr -> do
  let dir = pci addr
  present <- doesDirectoryExist dir
  when present $ do
    current <- words <$> readFile' (dir </> "driver_override")
    when (current == ["vfio-pci"]) $ do
      driver <- driverOf addr
      when (driver == Just "vfio-pci") $ writeFile (dir </> "driver/unbind") (addr ++ "\n")
      writeFile (dir </> "driver_override") "\n"
      writeFile "/sys/bus/pci/drivers_probe" (addr ++ "\n")
  where
    bound = S.fromList . concatMap functions . filter passthrough . M.elems
    removed = S.toList (bound old `S.difference` bound desired)
