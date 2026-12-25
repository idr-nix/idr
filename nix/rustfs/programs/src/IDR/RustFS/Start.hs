-- Starts RustFS with the pools that the member's place tells.
module IDR.RustFS.Start (start, assigned) where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, unless)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, removeIfExists, write)
import IDR.Common.Log (logLine)
import IDR.Common.State (encodeState)
import IDR.RustFS.Declaration
import IDR.RustFS.Http (Health (..), health, newManager)
import IDR.RustFS.Placement (current, identity)
import IDR.RustFS.Registry
import System.Environment (getEnv, getEnvironment)
import System.FilePath ((</>))
import System.Posix.Files (createSymbolicLink)
import System.Posix.Process (executeFile)

-- The member's label and the pools' arguments that it starts with. A
-- member of a pool on its way in starts with more pools than the others
-- have, which RustFS takes for a fault in members that have not begun to
-- serve, and ends them with it. So it starts once all of them serve, or
-- tell of drives that they do not reach, as only a member that has begun
-- does: the drives may be this member's, once the cluster took its pool up.
assigned :: Declaration -> Cluster -> IO (Text, [Text])
assigned d cluster = do
  name <- identity "/run/idr-mesh/host/instance.json"
  manager <- newManager
  let loop told = do
        (revision, r) <- current cluster.members d cluster.registry
        case (revision, r.founder, placeOf r name) of
          (Just since, Just founder, Just (k, i, _)) -> do
            let ahead = [l | Just (j, pool) <- [joiner r], j == k, pool.state == Joining, (l, _) <- serving r]
            starting <- filterM (fmap (\h -> not (h.ready || h.unavailable > 0)) . health manager . authority d) ahead
            if null starting
              then do
                -- The control unit can restart while this member serves.
                target <- privateFile (clusterFile d)
                write Atomic (Just 0o644) target (encodeState 1 (name, founder, since))
                pure (label k i, volumes d r (startsWith r k))
              else do
                unless told (logLine "Waiting until the cluster's members serve, before this member starts to join them")
                threadDelay 2000000
                loop True
          _ -> fail "This RustFS member has no place."
  loop False

start :: Declaration -> IO ()
start d = do
  (topology, arguments) <- case d.cluster of
    Nothing -> pure ([], standalone d)
    Just cluster -> do
      (own, arguments) <- assigned d cluster
      -- The member knows its own endpoints by its label, without a lookup,
      -- and waits for the others however long they take.
      pure ([("RUSTFS_LOCAL_ENDPOINT_HOST", T.unpack (host d own)), ("RUSTFS_STARTUP_TOPOLOGY_WAIT_MODE", "orchestrated")], arguments)
  forM_ (zip [1 :: Int ..] d.stateDirectories) $ \(number, directory) -> do
    let link = d.drivesDirectory </> show number
    removeIfExists link
    createSymbolicLink directory link
  let volumes' = T.unwords arguments
      file = d.runtime </> "pools.env"
  -- RustFS adds a pool to a running cluster through this file, which it
  -- then writes itself. It starts from its environment.
  target <- privateFile file
  write Atomic (Just 0o600) target (TE.encodeUtf8 ("RUSTFS_VOLUMES=\"" <> volumes' <> "\"\n"))
  credentials <- getEnv "CREDENTIALS_DIRECTORY"
  -- The environment takes text, which a secret's bytes must be.
  secrets <- forM (Map.toList d.secretEnvironment) $ \(variable, credential) -> do
    bytes <- BC.strip <$> BS.readFile (credentials </> credential)
    either (const (fail ("The secret for " <> T.unpack variable <> " is not UTF-8 text."))) (pure . (T.unpack variable,) . T.unpack) (TE.decodeUtf8' bytes)
  inherited <- getEnvironment
  let files = [(T.unpack variable, credentials </> credential) | (variable, credential) <- Map.toList d.secretFiles]
      ours = [("RUSTFS_VOLUMES", T.unpack volumes'), ("RUSTFS_CONFIG_FILE", file)] ++ topology ++ files ++ secrets
      taken = filter ((`elem` map fst inherited) . fst) ours
  unless (null taken) $ fail ("The environment sets " <> unwords (map fst taken) <> ", which the member's start sets.")
  executeFile d.server False [] (Just (inherited ++ ours))
