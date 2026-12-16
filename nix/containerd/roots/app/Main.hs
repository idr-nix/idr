{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Bits ((.&.))
import Data.ByteString.Char8 qualified as B
import Data.List (isPrefixOf, stripPrefix)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text qualified as T
import Foreign.C.Error (Errno (Errno), eNODEV, eNOENT)
import GHC.IO.Exception (IOException (ioe_errno))
import MAlonzo.Code.ForeignPolicy qualified as Policy
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath (isAbsolute, takeFileName, (</>))
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files
import System.Posix.Process (getProcessID)
import System.Process (readProcess)

-- A daemon and the shim it starts, identified by the store path of both.
newtype Generation = Generation FilePath deriving (Eq, Ord, Show)

generation :: FilePath -> Maybe Generation
generation path = do
  relative <- stripPrefix "/nix/store/" path
  let name = takeWhile (/= '/') relative
      (hash, suffix) = splitAt 32 name
  if length hash == 32 && all (\c -> c `elem` ("0123456789abcdfghijklmnpqrsvwxyz" :: String)) hash && suffix == "-idr-containerd-runtime"
    then Just (Generation ("/nix/store" </> name))
    else Nothing

link :: FilePath -> Generation -> FilePath
link roots (Generation path) = roots </> takeFileName path

owned :: FilePath -> Generation -> IO Bool
owned roots g@(Generation path) = do
  let file = link roots g
  st <- getSymbolicLinkStatus file
  if isSymbolicLink st && fileOwner st == 0
    then (== path) <$> readSymbolicLink file
    else pure False

optional :: IO a -> IO (Maybe a)
optional action = catchIOError (Just <$> action) $ \e ->
  if isDoesNotExistError e then pure Nothing else ioError e

directories :: FilePath -> IO [FilePath]
directories dir = do
  names <- listDirectory dir
  filterM (fmap (maybe False isDirectory) . optional . getSymbolicLinkStatus) (map (dir </>) names)

-- Containerd resolves this absolute path before reconnecting and can
-- delete the bundle on failure. Some tasks use a sandbox's shim and
-- legitimately have no shim-binary-path of their own.
savedGenerations :: FilePath -> FilePath -> IO (Set Generation)
savedGenerations view base = fmap S.unions $ forM ["io.containerd.runtime.v2.task", "io.containerd.sandbox.controller.v1.shim"] $ \plugin -> do
  let dir = (view ++ base) </> "state" </> plugin
  optional (getSymbolicLinkStatus dir) >>= \case
    Nothing -> pure S.empty
    Just st -> do
      unless (isDirectory st) (fail ("Invalid bundle directory " ++ dir))
      bundles <- visible dir >>= fmap concat . mapM visible
      S.fromList . catMaybes <$> mapM saved bundles
  where
    -- atomicDelete first renames a bundle to .<id>. LoadExistingShims
    -- skips hidden entries at both the namespace and task levels.
    visible dir = filter (not . isPrefixOf "." . takeFileName) <$> directories dir
    saved bundle = do
      let file = bundle </> "shim-binary-path"
      optional (getSymbolicLinkStatus file) >>= \case
        Nothing -> pure Nothing
        Just st -> do
          unless (isRegularFile st && fileSize st > 0 && fileSize st < 4096) (fail ("Invalid " ++ file))
          binary <- B.unpack <$> B.readFile file
          valid <-
            if isAbsolute binary && all (\c -> c /= '\NUL' && c /= '\n') binary
              then optional $ do
                target <- getFileStatus (view ++ binary)
                if isRegularFile target then fileAccess (view ++ binary) False False True else pure False
              else pure Nothing
          unless (valid == Just True) (fail ("Missing or invalid saved shim executable in " ++ file))
          pure (generation binary)

-- Grouped tasks can outlive the bundle that first started their shim.
-- The shim keeps its launching environment, even across daemon restarts.
-- Containers end during the walk. A cgroup removed meanwhile has no
-- processes, and reading its open files gives ENODEV.
members :: FilePath -> IO [String]
members group = catchIOError walk $ \e ->
  if ioe_errno e `elem` [Just missing, Just removed] then pure [] else ioError e
  where
    Errno missing = eNOENT
    Errno removed = eNODEV
    walk = do
      pids <- words . B.unpack <$> B.readFile (group </> "cgroup.procs")
      kind <- words . B.unpack <$> B.readFile (group </> "cgroup.type")
      if kind == ["domain", "threaded"]
        then pure pids
        else do
          children <- directories group
          rest <- mapM members children
          pure (pids ++ concat rest)

processGeneration :: String -> IO (Maybe Generation)
processGeneration pid = do
  env <- optional (B.readFile ("/proc" </> pid </> "environ"))
  pure $ do
    entries <- B.split '\NUL' <$> env
    case mapMaybe (B.stripPrefix "IDR_CONTAINERD_RUNTIME=") entries of
      [value] -> generation (B.unpack value)
      _ -> Nothing

-- Isolated workers place the daemon and shims in another delegated unit.
-- The kernel removes no populated cgroup.
held :: [FilePath] -> IO [String]
held groups = fmap concat . forM groups $ \group -> do
  unless ("/sys/fs/cgroup/" `isPrefixOf` group) (fail ("Invalid cgroup " ++ group))
  present <- maybe False isDirectory <$> optional (getSymbolicLinkStatus group)
  if present then members group else pure []

prune :: FilePath -> FilePath -> String -> FilePath -> [FilePath] -> Bool -> Set Generation -> IO ()
prune base roots unit systemctl holders stopped registered = do
  info <- lines <$> readProcess systemctl ["show", "--all", "--property=ActiveState,MainPID,ControlGroup", "--", unit] ""
  let field key = case mapMaybe (stripPrefix (key ++ "=")) info of
        [value] -> pure value
        _ -> fail ("Missing " ++ key ++ " for " ++ unit)
  state <- field "ActiveState"
  leader <- field "MainPID"
  group <- field "ControlGroup"
  forM_ (Policy.scan (T.pack state) stopped (S.size registered > 1)) $ \active -> do
    self <- show <$> getProcessID
    own <- case group of
      '/' : path | not (null path) -> members ("/sys/fs/cgroup" </> path)
      "" | leader == "0" -> pure []
      _ -> fail ("Missing cgroup for " ++ unit)
    pids <- (own ++) <$> held holders
    running <- S.fromList . catMaybes <$> mapM processGeneration (filter (/= self) pids)
    -- A timer runs on the host. Check the daemon's actual view of any
    -- private paths and confirm it is still there after the scan.
    let view = if active then "/proc/" ++ leader ++ "/root" else ""
    saved <- savedGenerations view base
    when active $ do
      current <- processGeneration leader
      unless (maybe False (\g -> S.member g registered && S.member g running) current) (fail ("Unknown daemon generation for " ++ unit))
    -- Finish both observations before releasing even one root.
    forM_ registered $ \g -> do
      ours <- owned roots g
      when (Policy.release ours (S.member g running) (S.member g saved)) (removeLink (link roots g))

main :: IO ()
main = do
  getArgs >>= \case
    base : roots : command -> do
      -- The runtime directory belongs to the worker's root when it runs in a
      -- user namespace. Its saved bundles can then only keep roots, never
      -- release them. The roots themselves stay with host root.
      forM_ [(base, False), (roots, True)] $ \(dir, root) -> do
        st <- getSymbolicLinkStatus dir
        unless (isDirectory st && (fileOwner st == 0 || not root) && fileMode st .&. 0o022 == 0) (fail ("Unsafe directory " ++ dir))
      withFileLock (roots </> "lock") Exclusive $ \_ -> do
        registered <- S.fromList . mapMaybe (generation . ("/nix/store" </>)) <$> listDirectory roots
        case command of
          ["prepare", nixStore, path]
            | Just g@(Generation target) <- generation path,
              path == target -> do
                forM_ registered $ \old -> do
                  ok <- owned roots old
                  unless ok (fail ("Unexpected GC root " ++ link roots old))
                saved <- savedGenerations "" base
                unless (saved `S.isSubsetOf` S.insert g registered) (fail ("Missing GC roots for shims in " ++ base))
                -- Nix coordinates --add-root with a concurrent collection and
                -- removes its indirect registration when the /run link vanishes.
                _ <- readProcess nixStore ["--store", "local", "--option", "substitute", "false", "--realise", path, "--add-root", link roots g] ""
                ok <- owned roots g
                unless ok (fail ("Failed to register " ++ path))
          "stop" : unit : systemctl : holders -> prune base roots unit systemctl holders True registered
          "prune" : unit : systemctl : holders -> prune base roots unit systemctl holders False registered
          _ -> fail "Expected prepare, stop or prune"
    _ -> fail "Expected runtime directory, roots directory and command"
