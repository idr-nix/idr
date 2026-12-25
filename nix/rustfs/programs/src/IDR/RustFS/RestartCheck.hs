-- Whether the cluster can do without this member for a restart.
module IDR.RustFS.RestartCheck (restartCheck) where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, when)
import Data.Maybe (isNothing)
import Data.Text qualified as T
import IDR.Common.Log (logLine)
import IDR.RustFS.Declaration
import IDR.RustFS.Http
import IDR.RustFS.Placement (current, identity)
import IDR.RustFS.Registry
import System.Clock (Clock (Monotonic), getTime, sec)
import System.Exit (die)

-- Waits, for at most the seconds given, until every other member of a
-- serving pool serves and reaches all the cluster's drives, and no pool is
-- committing: a set of drives then loses this member's drives alone, and a
-- member that restarts takes the pools up that the others have. A joining
-- pool may already serve during the commit.
restartCheck :: Int -> Declaration -> IO ()
restartCheck seconds d = case d.cluster of
  Nothing -> pure ()
  Just cluster -> do
    name <- identity "/run/idr-mesh/host/instance.json"
    manager <- newManager
    begun <- getTime Monotonic
    let loop told = do
          (revision, r) <- current cluster.members d cluster.registry
          -- The member started from the stored pools. Without them it would
          -- wait at its next start.
          when (isNothing revision) $ die "No restart: the mesh has no places for this cluster, its value rustfs-pools."
          when (isNothing (placeOf r name)) $ die "No restart: the cluster's pools have no place for this member, although it runs."
          let wait reason = do
                now <- getTime Monotonic
                unless told $ logLine ("Waiting to restart: " <> reason)
                if sec now - sec begun >= fromIntegral seconds
                  then die ("No restart: " <> reason)
                  else threadDelay 2000000 >> loop True
              active = serving r
          if
            | any ((== Committing) . (.state)) r.pools -> wait "a pool is being taken up"
            | name `notElem` map ((.name) . snd) active -> pure ()
            | any (\p -> p.state == Active && any isNothing p.members) r.pools -> wait "an active pool has an empty place"
            | otherwise -> do
                let others = [l | (l, m) <- active, m.name /= name]
                answers <- mapM (\l -> (l,) <$> health manager (authority d l)) others
                let lacking = [l | (l, h) <- answers, not (whole h)]
                unless (null lacking) $ wait ("these members do not serve with every drive: " <> unwords (map T.unpack lacking))
    loop False
