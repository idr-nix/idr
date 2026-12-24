{-# LANGUAGE OverloadedStrings #-}

-- The switch takes one observation before any withdrawals. A peer lost
-- during deployment cannot turn a failed upgrade into a successful one.
module IDR.Mesh.Rolling.Verify (plan, verify) where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, unless, when)
import Data.Aeson (withObject, (.:))
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Readiness qualified as Health
import IDR.Mesh.Common
import IDR.Mesh.Converge (snapshotDirectory)
import IDR.Mesh.Identity (MeshPrefix, ServiceId, instanceIdText)
import IDR.Mesh.PeerData (Peer (..), Snapshot (..), parseSnapshot)
import IDR.Mesh.Peers (snapshotVersion)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.UnitState (UnitState (..), unitRunning, unitStates)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((<.>), (</>))

directory, path :: FilePath
directory = "/run/idr-mesh-roll"
path = directory </> "verify.json"

type Plan = Map String (Maybe Text)

-- Only replicas of this service affect the decision. An expired
-- registration can still be a voting member of the application.
cluster :: ServiceId -> Snapshot -> Either String [Peer]
cluster service snapshot
  | Just own <- snapSelf snapshot, peerServiceId own /= service = Left "service ID changed"
  | Just peer <- find (not . peerPresent) siblings = Left (describePeer peer ++ " has no registration")
  | Just peer <- find (not . R.eligible . peerReadiness) siblings = Left (describePeer peer ++ " is " ++ T.unpack (R.state (peerReadiness peer)))
  | otherwise = Right siblings
  where
    siblings = filter ((== service) . peerServiceId) (snapPeers snapshot)
    describePeer = ("replica " ++) . T.unpack . instanceIdText . peerInstanceId

plan :: FilePath -> IO ()
plan file = do
  services <- readJson file :: IO (Map String (MeshPrefix, ServiceId))
  -- A new unit may not even be loaded in the old systemd manager. Its
  -- unavailable properties must not spoil the batch for running members.
  previous <- Set.fromList <$> filterM (doesFileExist . Health.reportPath) (Map.keys services)
  units <- unitStates (Set.toList previous)
  let select name (prefix, service) = do
        let current = Map.lookup name units
            serving = maybe False unitRunning current
            -- Systemd can retain the invocation ID of a stopped unit.
            old = if serving then current >>= unitInvocation else Nothing
        wasReady <- case old of
          Just i -> maybe False Health.ready <$> Health.readReadiness name i
          _ -> pure False
        let checkPeers value = do
              scope <- withObject "mesh peer snapshot" (.: "ipv6Prefix") value
              if scope /= prefix
                then pure (Left "mesh prefix changed")
                else cluster service <$> parseSnapshot prefix value
            local why = Nothing <$ logLine (name ++ " accepts local startup because " ++ why)
            require why = Just old <$ logLine (name ++ " requires mesh readiness on replacement because " ++ why)
        peers <- readStateWith snapshotVersion checkPeers (snapshotDirectory </> name <.> "json")
        case peers of
          _ | Set.member name previous && not (Map.member name units) -> local "systemd state is unavailable"
          _ | serving && not wasReady -> local "the current invocation has no fresh passing health report"
          Just (Left why) -> local why
          Just (Right (_ : _)) -> require "all observed replicas are ready"
          _ | wasReady -> require "the local replica is ready and no siblings are visible"
          _ -> local "no running member or healthy cluster was observed"
  selected <- Map.mapMaybe id <$> Map.traverseWithKey select services
  createDirectoryIfMissing False directory
  atomicWritePrivate path (encodeState 1 selected)

-- The systemd unit runs after the local starts. Only a new invocation
-- needs to pass, and every sample must belong to the running process.
verify :: Int -> IO (Set.Set String) -> IO ()
verify seconds start = do
  selected <- fromMaybe Map.empty <$> readState 1 path :: IO Plan
  removeIfExists path
  detached <- start
  untilTime <- (+ fromIntegral seconds) <$> Health.bootSeconds
  let loop first pending = unless (null pending) $ do
        units <- unitStates pending
        let missing name = case Map.lookup name units of
              Just u
                | unitRunning u && unitNetworkReady u,
                  Just i <- unitInvocation u ->
                    if Map.lookup name selected == Just (Just i)
                      then pure False
                      else not . maybe False Health.ready <$> Health.readReadiness name i
              Just u | unitIdle u && unitActive u == "inactive" && Map.lookup name selected == Just Nothing -> pure False
              Just u | unitIdle u -> fail (name ++ " stopped before becoming ready")
              _ -> pure True
        remaining <- filterM missing pending
        unless (null remaining) $ do
          now <- Health.bootSeconds
          when (now >= untilTime) $ fail ("Mesh readiness timed out after " ++ show seconds ++ "s for " ++ unwords remaining)
          when (first || remaining /= pending) $
            logLine ("Waiting for mesh readiness of " ++ unwords remaining)
          threadDelay 1000000
          loop False remaining
  loop True (Map.keys (selected `Map.withoutKeys` detached))
