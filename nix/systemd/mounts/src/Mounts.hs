{-# LANGUAGE DeriveAnyClass #-}

module Mounts
  ( Plan,
    attach,
    reconcile,
    release,
    preflight,
    Command (..),
    caller,
    each,
    saved,
    viewsChanged,
    load,
    socketPath,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall (..), bracket, throwIO)
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.Aeson (FromJSON, ToJSON, parseJSON)
import Data.ByteString.Char8 qualified as B
import Data.Char (isHexDigit)
import Data.List (isPrefixOf, isSuffixOf, nub, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (Held (..), encodeState, readHeld, readJson)
import Kernel
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Numeric (readOct)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, listDirectory)
import System.Environment (getExecutablePath)
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath (splitDirectories, takeDirectory, (</>))
import System.IO (readFile')
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files (deviceID, fileID, getFdStatus, readSymbolicLink, setFileMode, setOwnerAndGroup)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (signalProcess, softwareTermination)
import System.Posix.Types (Fd)
import System.Posix.User (getGroupEntryForName, getUserEntryForName, groupID, userID)
import System.Process (callProcess, readProcess)
import System.Timeout (timeout)

data Creation = Creation {user, group, mode :: String, defaultAcl :: Bool}
  deriving (Eq, Generic, FromJSON, ToJSON)

data Mount = Mount
  { key :: String,
    source :: FilePath,
    private :: Bool,
    receive :: Bool,
    mounts :: [FilePath],
    filesystems :: Map FilePath String,
    providers :: [String],
    create :: Maybe Creation,
    membership :: Maybe String,
    working :: Bool,
    onChange :: String,
    origin :: Maybe (String, String, String)
  }
  deriving (Eq, Generic, FromJSON, ToJSON)

type Views = Map FilePath Mount

type Plan = Map String Views

data Installed = Installed {spec :: Mount, identity :: String}
  deriving (Generic, FromJSON, ToJSON)

data Command = Main | Hook | Shutdown deriving (Eq)

data Receipt = Receipt {invocation :: String, namespace :: String, views :: Map FilePath Installed, reload :: Bool, staged :: Maybe (FilePath, Installed)}
  deriving (Generic, FromJSON, ToJSON)

root, pins, stage, socketPath :: FilePath
root = "/run/idr-shared-mounts"
pins = root </> "pins"
stage = root </> "tree"
socketPath = root ++ ".sock"

load :: FilePath -> IO Plan
load = readJson

saved :: (FromJSON a) => FilePath -> IO (Maybe a)
saved path =
  readHeld 1 parseJSON path >>= \case
    Absent -> pure Nothing
    Unusable reason -> fail (path ++ ": " ++ reason)
    Held x -> pure (Just x)

save :: (ToJSON a) => FilePath -> a -> IO ()
save path x = do
  file <- File.privateFile path
  File.write File.Atomic (Just 0o600) file (encodeState 1 x)

-- Serialize only setup and the inventory on /run. Storage I/O must not
-- hold this lock: a remote filesystem may block indefinitely.
locked :: IO a -> IO a
locked action = do
  createDirectoryIfMissing True root
  setFileMode root 0o700
  withFileLock (root </> "lock") Exclusive $ \_ -> do
    createDirectoryIfMissing True pins
    createDirectoryIfMissing True stage
    createDirectoryIfMissing True (root </> "views")
    unlessM (mounted pins) $ bind pins pins
    isolate pins
    action

withKeys :: [String] -> IO a -> IO a
withKeys keys action = foldr acquire action (sort (nub keys))
  where
    acquire key next = withFileLock (root </> ("lock-" ++ key)) Exclusive (const next)

unlessM :: IO Bool -> IO () -> IO ()
unlessM check action = check >>= flip unless action

-- Use the first unit below the slice hierarchy. A delegated subtree
-- must not be able to impersonate a different service.
caller :: String -> IO String
caller pid = do
  groups <- lines <$> readFile' ("/proc/" ++ pid ++ "/cgroup")
  case [dropWhile (isSuffixOf ".slice") (drop 1 (splitDirectories path)) | '0' : ':' : ':' : path <- groups] of
    [unit : _] | ".service" `isSuffixOf` unit -> pure unit
    _ -> fail "request outside a service cgroup"

-- Walk missing components relative to a verified parent. Never follow
-- a symlink supplied by a writer in a shared directory.
mkdir :: FilePath -> IO ()
mkdir path = do
  exists <- doesDirectoryExist path
  unless exists $ do
    let parent = takeDirectory path
    mkdir parent
    withDirectory parent $ \fd -> createDirectoryIfMissing False (fdPath fd </> last (splitDirectories path))
  withDirectory path (const (pure ()))

originOf :: Fd -> IO (String, String, String)
originOf fd = do
  marker <- mountId fd
  status <- getFdStatus fd
  pure (marker, show (deviceID status), show (fileID status))

prepare :: Mount -> IO Mount
prepare m = do
  forM_ m.mounts $ \path -> unlessM (mounted path) (fail ("Missing mount " ++ path))
  forM_ m.create $ \c -> do
    mkdir m.source
    uid <- userID <$> getUserEntryForName c.user
    gid <- groupID <$> getGroupEntryForName c.group
    withDirectory m.source $ \fd -> do
      let path = fdPath fd
      setOwnerAndGroup path uid gid
      case readOct c.mode of
        [(mode, "")] -> bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \dir ->
          File.setAccessMode Nothing dir mode
        _ -> fail ("Invalid mode " ++ c.mode)
      pid <- getProcessID
      let target = "/proc/" ++ show pid ++ "/fd/" ++ show fd
      if c.defaultAcl
        then callProcess "setfacl" ["--default", "--set", "u::rwx,g::rwx,o::---", target]
        else do
          defaults <- readProcess "getfacl" ["-cpd", target] ""
          when (words defaults == ["user::rwx", "group::rwx", "other::---"]) $
            callProcess "setfacl" ["--remove-default", target]
  withDirectory m.source $ \fd -> do
    origin@(_, device, inode) <- originOf fd
    when m.private $ do
      let path = generation m.key origin
      old <- saved (pins </> m.key)
      when (isJust old && old /= Just origin) (idle m)
      unlessM (mounted path) $ do
        writeFile path ""
        pin path $ withDirectory m.source $ \local -> do
          current <- getFdStatus local
          unless (show (deviceID current) == device && show (fileID current) == inode) (fail "Source changed before pinning")
          share (fdPath local) stage
      when (old /= Just origin) (save (pins </> m.key) origin)
    pure m {origin = Just origin}

-- Keep the previous tree until every outgoing invocation has finished
-- its stop hooks, even when the host directory changed in place.
generation :: String -> (String, String, String) -> FilePath
generation key (mount, device, inode) = pins </> key ++ "-" ++ mount ++ "-" ++ device ++ "-" ++ inode

pinFor :: Mount -> IO FilePath
pinFor m = maybe (fail "Missing source identity") (pure . generation m.key) m.origin

idle :: Mount -> IO ()
idle m = do
  paths <- listDirectory pins
  forM_ [pins </> file | file <- paths, (m.key ++ "-") `isPrefixOf` file] $ \path -> do
    exists <- mounted path
    when exists $ withNamespace path $ \ns -> inNamespace ns $ do
      busy <- below stage
      when busy (fail ("Active submounts below " ++ m.source))

release :: String -> IO ()
release key = do
  locked (pure ())
  withKeys [key] $ do
    paths <- listDirectory pins
    mapM_ (retire . (pins </>)) [file | file <- paths, (key ++ "-") `isPrefixOf` file]
    File.removeIfExists (pins </> key)

retire :: FilePath -> IO ()
retire path = do
  exists <- mounted path
  when exists $ unmount path
  File.removeIfExists path

withSource :: Mount -> (Fd -> IO a) -> IO a
withSource m action
  | m.private = do
      path <- pinFor m
      withNamespace path $ \ns -> inNamespace ns (withDirectory stage action)
  | otherwise = withDirectory m.source action

sameTree :: Mount -> Mount -> Bool
sameTree a b = a.key == b.key && a.receive == b.receive && (b.origin == Nothing || a.origin == b.origin)

verify :: Namespace -> FilePath -> Installed -> IO ()
verify ns path old = do
  (current, children) <- inNamespace ns $ do
    identity <- withDirectory path mountId
    nested <- below path
    pure (identity, nested)
  groupBusy <-
    if old.spec.private && not children
      then do
        path' <- pinFor old.spec
        exists <- mounted path'
        if exists then withNamespace path' $ \group -> inNamespace group (below stage) else pure False
      else pure False
  unless (Policy.replace (current == old.identity) children groupBusy) $
    fail ("Changed mount identity or active submount at " ++ path)

-- An anchor stops umount from propagating to the source. A replacement
-- goes underneath the current tree so a lookup never sees the host path.
put :: Namespace -> FilePath -> Mount -> Maybe Installed -> (Installed -> IO ()) -> IO Installed
put ns path m old record = do
  mkdir path
  forM_ old (verify ns path)
  let open = withSource m (\source -> clone source m.receive)
  bracket open closeFd $ \tree -> do
    installed <- Installed m <$> mountId tree
    unless (isJust old) $ inNamespace ns $ do
      mkdir path
      withDirectory path $ \target -> bind (fdPath target) path
      anchor path m.receive
    record installed
    inNamespace ns $ do
      install tree path (isJust old)
      when (isJust old) (unmount path)
      confirm path installed

confirm :: FilePath -> Installed -> IO Installed
confirm path installed = do
  visible <- withDirectory path mountId
  unless (visible == installed.identity) (fail ("Unexpected mount at " ++ path))
  pure installed

-- A busy mount can remain on top of a staged tree. Its parent ID tells
-- us whether move_mount completed, including after a process interruption.
recover :: Namespace -> Receipt -> IO Receipt
recover ns current = case current.staged of
  Nothing -> pure current
  Just (target, next) -> inNamespace ns $ do
    visible <- withDirectory target mountId
    parent <- parentId visible
    pure $
      if visible == next.identity
        then current {views = M.insert target next current.views, staged = Nothing}
        else if parent == next.identity then current else current {staged = Nothing}

receipt :: String -> FilePath
receipt unit = root </> "views" </> unit

-- A failed switch may already have installed the next configuration.
-- Compare against the live receipt, including same-path replacements.
viewsChanged :: Plan -> String -> IO Bool
viewsChanged plan unit = do
  current <- saved @Receipt (receipt unit)
  let wanted = M.findWithDefault M.empty unit plan
      -- Include the full storage contract, in particular providers and
      -- memberships that can require a restart even with the same tree.
      contract m = m {origin = Nothing, working = False, onChange = "none"}
      changedSource installed = do
        origin <- trySync (withDirectory installed.spec.source originOf)
        pure (either (const True) (\value -> Just value /= installed.spec.origin) origin)
  case current of
    Nothing -> pure (not (M.null wanted))
    Just r
      | isJust r.staged || M.map (contract . (.spec)) r.views /= M.map contract wanted -> pure True
      | otherwise -> or <$> traverse changedSource r.views

attach :: Plan -> String -> String -> Command -> Namespace -> IO ()
attach plan unit pid command ns = do
  desired <- maybe (fail ("No declared mounts for " ++ unit)) pure (M.lookup unit plan)
  ident <- namespaceId ns
  host <- withNamespace "/proc/1/ns/mnt" namespaceId
  when (ident == host) (fail "Refusing the host mount namespace")
  environment <- B.split '\0' <$> B.readFile ("/proc/" ++ pid ++ "/environ")
  invocation <- case [B.unpack v | entry <- environment, Just v <- [B.stripPrefix "INVOCATION_ID=" entry]] of
    [value] -> pure value
    _ -> fail "Missing service invocation ID"
  old <- locked $ do
    recorded <- saved @Plan previous
    unless (isJust recorded) (save previous plan)
    saved @Receipt (receipt unit)
  -- The new generator is already active when a switch requests a
  -- restart. A stop hook must flush the outgoing invocation's data.
  let wanted = case old of
        Just r | command == Shutdown && r.invocation == invocation -> M.map (.spec) r.views
        _ -> desired
      installView path spec = do
        ready <-
          if command == Shutdown && isJust spec.origin
            then do
              checkSource spec
              pure spec
            else prepare spec
        put ns path ready Nothing (const (pure ()))
  withKeys (map key (M.elems wanted)) $ do
    installed <- M.traverseWithKey installView wanted
    when (command == Main) $ save (receipt unit) (Receipt invocation ident installed False Nothing)

checkSource :: Mount -> IO ()
checkSource m = do
  forM_ m.mounts $ \path -> unlessM (mounted path) (fail ("Missing mount " ++ path))
  if m.private
    then do
      pinPath <- pinFor m
      unlessM (mounted pinPath) (fail ("Missing private mount " ++ m.source))
    else withDirectory m.source $ \fd -> do
      current <- originOf fd
      unless (Just current == m.origin) (fail ("Host mount changed at " ++ m.source))

members :: Views -> [String]
members = sort . nub . foldMap (maybe [] pure . membership)

services :: Views -> [String]
services = sort . nub . foldMap providers

changed :: Views -> Views -> [Mount]
changed old new = differences old new ++ differences new old
  where
    differences a b = M.elems (M.differenceWith (\x y -> if sameTree x y then Nothing else Just x) a b)

pidOf :: String -> IO String
pidOf name = do
  let observe = do
        state <- lines <$> readProcess "systemctl" ["show", "-p", "MainPID", "-p", "ActiveState", name] ""
        -- ExecStopPost can still need the outgoing tree after MainPID
        -- is cleared. Never retire it under a pending stop job.
        if "ActiveState=deactivating" `elem` state
          then threadDelay 250000 >> observe
          else pure (concat [drop 8 line | line <- state, "MainPID=" `isPrefixOf` line])
  timeout 60000000 observe >>= maybe (fail ("Still stopping " ++ name)) pure

participant :: String -> (Maybe Namespace -> Maybe Receipt -> IO ()) -> IO ()
participant unit action = do
  pid <- pidOf unit
  if pid == "0" || null pid
    then do
      state <- words <$> readProcess "systemctl" ["show", "-p", "SubState", "--value", unit] ""
      when (state == ["exited"]) (saved (receipt unit) >>= action Nothing)
    else
      inspect pid `catchIOError` \e -> do
        -- A short run can end at any point of this.
        latest <- pidOf unit
        if latest == pid then ioError e else participant unit action
  where
    inspect pid = withNamespace ("/proc/" ++ pid ++ "/ns/mnt") $ \ns -> do
      who <- caller pid
      unless (who == unit) (fail ("Main process changed for " ++ unit))
      ident <- namespaceId ns
      current <- saved (receipt unit)
      known <- traverse (recover ns) (current >>= \r -> if r.namespace == ident then Just r else Nothing)
      action (Just ns) known

checkChanges :: Namespace -> Receipt -> Views -> IO ()
checkChanges ns old wanted =
  forM_ (M.toList old.views) $ \(path, installed) ->
    unless (maybe False (sameTree installed.spec) (M.lookup path wanted)) (verify ns path installed)

previous :: FilePath
previous = root </> "active.json"

each :: [String] -> (String -> IO ()) -> IO ()
each names action = do
  results <- forM names $ \name ->
    trySync (action name) >>= \case
      Left e -> logLine (name ++ ": " ++ describe e) >> pure False
      Right () -> pure True
  unless (and results) (fail "One or more service checks failed")

preflight :: Plan -> IO ()
preflight plan = do
  old <- fromMaybe M.empty <$> saved @Plan previous
  let remaining = [m.key | views <- M.elems plan, m <- M.elems views]
  forM_ (M.elems old) $ \views -> forM_ views $ \m ->
    when (m.private && m.key `notElem` remaining) (idle m)
  each (M.keys old) $ \unit -> participant unit $ \ns current ->
    forM_ ns $ \live -> forM_ current $ \r -> checkChanges live r (M.findWithDefault M.empty unit plan)

update :: String -> Namespace -> Receipt -> Views -> IO ()
update unit ns old wanted = do
  checkChanges ns old wanted
  let path = receipt unit
      obsolete = M.difference old.views wanted
      record views = views <$ save path old {views = views, staged = Nothing}
      remove views target = do
        inNamespace ns $ do
          unmount target
          unmount target
        record (M.delete target views)
      replace views (target, m) = do
        installed <- case M.lookup target views of
          Just existing | sameTree existing.spec m -> do
            actual <- inNamespace ns (withDirectory target mountId)
            unless (actual == existing.identity) (fail ("Lost mount at " ++ target))
            pure existing {spec = m}
          prior -> case old.staged of
            Just (whereTo, next) | target == whereTo -> inNamespace ns $ do
              unmount target
              confirm target next
            _ -> put ns target m prior $ \next ->
              save path old {views = views, staged = Just (target, next)}
        record (M.insert target installed views)
  restored <- case old.staged of
    Just (target, next) -> replace old.views (target, next.spec)
    Nothing -> pure old.views
  active <- foldM replace restored (M.toList wanted)
  _ <- foldM remove active (M.keys obsolete)
  pure ()

-- A parent and its child cannot be exchanged in place without first
-- removing the old tree. Use a fresh namespace for these moves.
overlaps :: Views -> Views -> Bool
overlaps old new =
  or
    [ (a ++ "/") `isPrefixOf` b || (b ++ "/") `isPrefixOf` a
    | a <- M.keys (old `M.difference` new),
      b <- M.keys (new `M.difference` old)
    ]

-- The lower mount stays in place during a swap. Check the actual
-- propagation flags before reusing it, including for older namespaces.
needsAnchor :: Namespace -> Receipt -> Views -> IO Bool
needsAnchor ns old wanted =
  inNamespace ns $
    or <$> sequence (M.intersectionWithKey check old.views wanted)
  where
    check target installed next
      | sameTree installed.spec next = pure False
      | installed.spec.receive /= next.receive = pure True
      | next.receive = pure False
      | otherwise = do
          -- A busy view can have its replacement between it and the anchor.
          let lower = case old.staged of
                Just (path, staged) | path == target -> staged
                _ -> installed
          not <$> sharedParent lower.identity

refresh :: String -> Views -> IO ()
refresh unit desired = participant unit $ \ns current -> case current of
  Nothing -> unless (M.null desired) restart
  Just old | services (M.map (.spec) old.views) /= services desired -> restart
  Just old -> do
    -- A daemon reload updates RequiresMountsFor, but only a new
    -- start job pulls in a filesystem that is currently inactive.
    forM_ (M.toList (foldMap filesystems desired)) $ \(path, mount) ->
      unlessM (mounted path) (callProcess "systemctl" ["start", mount])
    let prior = M.map (.spec) old.views
        keys = map key (M.elems desired ++ M.elems prior)
        added = M.difference (foldMap filesystems desired) (foldMap filesystems prior)
    forM_ added $ \mount -> callProcess "systemctl" ["start", "idr-shared-mount@" ++ mount ++ ".service"]
    wanted <- withKeys keys (traverse prepare desired)
    replaceAnchor <- maybe (pure False) (\live -> needsAnchor live old wanted) ns
    let changes = changed prior wanted
        abandoned = case old.staged of
          Just (target, next) -> not (maybe False (sameTree next.spec) (M.lookup target wanted))
          Nothing -> False
        needsRestart = abandoned || replaceAnchor || overlaps prior wanted || members prior /= members wanted || any (\m -> m.working || m.onChange == "restart") changes
        needsReload = old.reload || any ((== "reload") . onChange) changes
    case ns of
      Nothing -> when (needsRestart || not (null changes)) restart
      Just _ | needsRestart -> restart
      Just live -> do
        withKeys keys (update unit live old {reload = needsReload} wanted)
        when needsReload $ do
          callProcess "systemctl" ["reload", unit]
          locked $ do
            result <- saved (receipt unit)
            forM_ result $ \r -> save (receipt unit) (r :: Receipt) {reload = False}
  where
    -- A failed restart ends the process too. As an IOError, participant
    -- would take that for the end of a short run and look again.
    restart = callProcess "systemctl" ["try-restart", unit] `catchIOError` (throwIO . ErrorCall . show)

-- A stop hook can activate the outgoing helper after NixOS has selected
-- units to stop. Only retire that version: a second apply can overlap
-- new service starts. The socket stays open for the next request.
retireOldHelper :: IO ()
retireOldHelper = do
  pid <- pidOf "idr-shared-mounts.service"
  unless (null pid || pid == "0") $ do
    current <- getExecutablePath
    running <- File.optionalFile (readSymbolicLink ("/proc/" ++ pid ++ "/exe"))
    when (maybe False (/= current) running) $
      -- Signal this process, not the unit: after an idle timeout, the unit
      -- may already run the incoming helper.
      signalProcess softwareTermination (read pid) `catchIOError` \e ->
        unless (isDoesNotExistError e) (ioError e)

reconcile :: Plan -> IO ()
reconcile plan = do
  retireOldHelper
  old <- fromMaybe M.empty <$> saved @Plan previous
  let inventory = plan `M.union` old
  locked $ save previous inventory
  each (M.keys inventory) $ \unit -> refresh unit (M.findWithDefault M.empty unit plan)
  let wanted = [m.key | views <- M.elems plan, m <- M.elems views, m.private]
  files <- listDirectory pins
  -- Atomic state writes use temporary names in this directory.
  let owned name = let key = takeWhile (/= '-') name in length key == 20 && all isHexDigit key
  forM_ (filter owned files) $ \file -> do
    let key = takeWhile (/= '-') file
        path = pins </> file
    withKeys [key] $
      if key `notElem` wanted
        then retire path
        else when (file /= key) $ do
          current <- saved (pins </> key)
          when ((generation key <$> current) /= Just path) (retire path)
  locked $ do
    mapM_ (File.removeIfExists . receipt) (M.keys (M.difference old plan))
    save previous plan
