-- A lease holder transfers one range at a time. Valkey keeps the migration
-- and the slot owners, so a successor resumes from what actually moved.
module IDR.Valkey.Rebalance (rebalance) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM, unless, when)
import Data.Aeson (withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.List (sort, sortOn)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Revision, revisionNumber, thisVersion)
import IDR.Common.State qualified as State
import IDR.Valkey.Cluster (items, shardsOf)
import IDR.Valkey.Declaration
import IDR.Valkey.Discovery (awaitOwnAddress, peerFields)
import IDR.Valkey.Kernel.Types (Range (..))
import IDR.Valkey.Placement (expansion, identity)
import IDR.Valkey.Render (firstPassword, readPasswords)
import IDR.Valkey.Resp
import MAlonzo.Code.IDR.Valkey.Foreign (canMove)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnv)
import System.FilePath (takeBaseName, (</>))

holds :: IO Bool
holds = do
  value <- State.readJson "/run/idr-mesh/leases/valkey-rebalance.json"
  let lease = withObject "lease" $ \o -> thisVersion o >> ((,) <$> o .: "held" <*> o .: "until")
  (held, expiry) <- either fail pure (parseEither lease value)
  now <- getPOSIXTime
  pure (held && now < fromInteger expiry)

data Shard = Shard {primary :: ByteString, nodes :: [ByteString], ranges :: [Range]}
  deriving (Eq)

count :: Shard -> Integer
count shard = sum [b - a + 1 | Range a b <- shard.ranges]

-- Require agreement on both data placement and replication, including
-- the newly joined shard that does not own any slots yet.
inspect :: Connection -> IO (ByteString, [Shard])
inspect c = do
  node <- maybe (fail "Missing Valkey node ID") pure . bulk =<< command_ 3 c ["CLUSTER", "MYID"]
  status <- report c ["CLUSTER", "INFO"]
  unless (M.lookup "cluster_state" status == Just "ok" && M.lookup "cluster_slots_ok" status == Just "16384") $ fail "Cluster is not ready"
  replication <- info c ["replication"]
  when (M.lookup "role" replication == Just "slave") $
    unless (M.lookup "master_link_status" replication == Just "up" && M.lookup "master_sync_in_progress" replication == Just "0") $
      fail "Replica is synchronizing"
  migrations <- command_ 3 c ["CLUSTER", "GETSLOTMIGRATIONS"]
  unless (all (\job -> lookup "state" (fields job) `elem` map Just ["success", "cancelled", "failed"]) (items migrations)) $
    fail "Slot migration in progress"
  table <- shardsOf <$> command_ 3 c ["CLUSTER", "SHARDS"]
  shards <- forM table $ \(ranges, members) -> do
    unless (all (\(_, _, health) -> health == "online") members) $ fail "Not all nodes are online"
    case [i | (i, "master", _) <- members] of
      [leader] -> pure (Shard leader (sort [i | (i, _, _) <- members]) ranges)
      _ -> fail "Missing shard primary"
  pure (node, sortOn (.primary) shards)

rebalance :: Declaration -> IO ()
rebalance d = do
  automatic <- maybe (fail "Expected automatic placement") pure d.automatic
  let run = do
        holder <- holds
        when holder $ expansion automatic >>= mapM_ (balance d automatic)
      loop previous = do
        problem <- either (Just . describe) (const Nothing) <$> trySync run
        when (problem /= previous) $ mapM_ (logLine . ("Rebalance: " <>)) problem
        threadDelay 5000000
        loop problem
  loop Nothing

balance :: Declaration -> Automatic -> (Revision, Int, [[Text]]) -> IO ()
balance d automatic event@(revision, first, groups) = do
  owner <- identity "/run/idr-mesh/host/instance.json"
  address <- awaitOwnAddress
  peers <- peerFields d.peers (\o -> (,) <$> o .: "name" <*> o .: "address")
  let addresses = M.fromList ((owner, show address) : peers)
      -- Groups retired and forgotten by Valkey have no registered members.
      live = [(i, g) | (i, g) <- zip [1 ..] groups, i >= first || any (`M.member` addresses) g]
  password <- readPasswords d >>= (\p -> firstPassword p d.members)
  let connect host = with 3 (Tcp host d.port) (Login "idr" password)
  observations <- forM live $ \(i, group) -> do
    members <- forM group $ \name -> do
      host <- maybe (fail "Waiting for all shard members") pure (M.lookup name addresses)
      (node, table) <- connect host inspect
      pure (node, host, table)
    pure (i, members)
  let allNodes = concatMap snd observations
      byId = M.fromList [(node, host) | (node, host, _) <- allNodes]
      named = [(i, sort [node | (node, _, _) <- members]) | (i, members) <- observations]
  table <- case [t | (_, _, t) <- allNodes] of
    t : ts | all (== t) ts -> pure t
    _ -> fail "Waiting for slot maps to agree"
  unless
    ( sort (map snd named) == sort (map (.nodes) table)
        && M.size byId == length allNodes
        && sort [s | shard <- table, Range a b <- shard.ranges, s <- [a .. b]] == [0 .. 16383]
    )
    $ fail "Waiting for all replicas and complete slot ownership"
  let new = [shard | shard <- table, (i, ids) <- named, i >= first, shard.nodes == ids]
      -- Another shard may join while a previous expansion is running.
      -- Its predecessor can now have more than the new share.
      donors = sortOn count table
      share = 16384 `div` toInteger (length table)
      current = do
        same <- (== Just event) <$> expansion automatic
        held <- holds
        unless (held && same) $ fail "Lease or placement changed"
  case sortOn count (filter ((< share) . count) new) of
    [] -> do
      current
      runtime <- takeWhile (/= ':') <$> getEnv "RUNTIME_DIRECTORY"
      let directory = runtime </> "acknowledged" </> takeBaseName automatic.file
      createDirectoryIfMissing True directory
      BC.writeFile (directory </> show (revisionNumber revision)) ""
    target : _ -> case reverse donors of
      source : _
        | Range a b : _ <- source.ranges,
          Just host <- M.lookup source.primary byId -> do
            let n = minimum [b - a + 1, count source - share, share - count target]
            unless (n > 0 && canMove share (count source) (count target) n) $ fail "No safe donor"
            connect host $ \c -> do
              actual <- bulk <$> command_ 3 c ["CLUSTER", "MYID"]
              unless (actual == Just source.primary) $ fail "Source address changed"
              current
              logLine ("Transferring " ++ show n ++ " slots to " ++ BC.unpack target.primary)
              _ <- command_ 5 c ["CLUSTER", "MIGRATESLOTS", "SLOTSRANGE", BC.pack (show a), BC.pack (show (a + n - 1)), "NODE", target.primary]
              pure ()
      _ -> fail "No source for slot migration"
