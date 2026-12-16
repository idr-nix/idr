{-# LANGUAGE OverloadedStrings #-}

-- The switch takes one observation before any withdrawals. A peer lost
-- during deployment cannot turn a failed upgrade into a successful one.
module IDR.Mesh.Rolling.Verify (plan, verify) where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, unless, when)
import Data.Aeson (FromJSON (..), withObject, (.:))
import Data.ByteString.Char8 qualified as BS
import Data.Foldable (toList)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Readiness qualified as Health
import IDR.Mesh.Common
import IDR.Mesh.Converge (snapshotDirectory)
import IDR.Mesh.Identity (MeshPrefix, ServiceId, instanceIdText, serviceIdText)
import IDR.Mesh.PeerData (Peer (..), Snapshot (..), parseSnapshot)
import IDR.Mesh.Peers (snapshotVersion)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.UnitState (UnitState (..), unitRunning, unitStates)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (stripExtension, (<.>), (</>))

directory, path :: FilePath
directory = "/run/idr-mesh-roll"
path = directory </> "verify.json"

data Workload = Workload
  { prefix :: MeshPrefix,
    service :: ServiceId,
    checkReplacement :: Bool,
    -- Whether any one member of the peer is enough.
    dependencies :: Map ServiceId Bool,
    -- Further units that wait for the dependencies.
    dependents :: [String],
    -- Linked peers are local units, outside the registration snapshot.
    links :: Map String Bool
  }

instance FromJSON Workload where
  parseJSON = withObject "deployment workload" $ \o ->
    Workload <$> o .: "ipv6Prefix" <*> o .: "id" <*> o .: "verify" <*> o .: "dependencies" <*> o .: "dependents" <*> o .: "links"

data Wait = Background | Startup | Ready (Maybe Text)

-- Replacements that need fresh health, and services whose jobs the
-- deployment leaves to systemd. Both decisions expire with this plan.
type Plan = (Map String (Maybe Text), Set.Set String)

-- An expired registration can still be a voting member of the application.
unhealthy :: [Peer] -> Maybe String
unhealthy members
  | Just p <- find (not . peerPresent) members = Just (describePeer p ++ " has no registration")
  | Just p <- find (not . R.eligible . peerReadiness) members = Just (describePeer p ++ " is " ++ T.unpack (R.state (peerReadiness p)))
  | otherwise = Nothing
  where
    describePeer = ("replica " ++) . T.unpack . instanceIdText . peerInstanceId

plan :: FilePath -> IO ()
plan file = do
  services <- readJson file :: IO (Map String Workload)
  -- A new unit may not even be loaded in the old systemd manager. Its
  -- unavailable properties must not spoil the batch for running members.
  previous <- Set.fromList <$> filterM (doesFileExist . Health.reportPath) (Map.keys services)
  let linked = Map.unions (map links (Map.elems services))
  observers <-
    if all (null . dependencies) services
      then pure Set.empty
      else Set.fromList . mapMaybe (stripExtension "json") <$> listIfPresent snapshotDirectory
  units <- unitStates (Set.toList (previous <> Map.keysSet linked <> observers))
  let running name = case Map.lookup name units of
        Just u | unitRunning u && unitNetworkReady u -> unitInvocation u
        _ -> Nothing
      fresh name = case running name of
        Just i -> maybe False Health.ready <$> Health.readReadiness name i
        _ -> pure False
  ready <- Set.fromList <$> filterM fresh (Set.toList (previous <> Map.keysSet (Map.filter id linked)))
  let up = Map.keysSet (Map.filter unitRunning units)
      stopped = Map.withoutKeys services up
      needed = Set.fromList [(prefix w, peer) | w <- Map.elems stopped, peer <- Map.keys (dependencies w)]
      sources = if null needed then Map.keysSet services else Map.keysSet services <> up
      readView name = readStateWith snapshotVersion parse (snapshotDirectory </> name <.> "json")
      parse value = do
        scope <- withObject "mesh peer snapshot" (.: "ipv6Prefix") value
        (scope,) <$> parseSnapshot scope value
  snapshots <- Map.mapMaybe id <$> traverse readView (Map.fromSet id sources)
  let unavailable (name, checked) = running name == Nothing || (checked && not (Set.member name ready))
      -- Stopped workloads no longer follow their peers. Share the most
      -- recent observation of each dependency across all such clients.
      views =
        Map.fromListWith
          newer
          [ ((scope, peer), (snapRevision s, ps))
          | (n, (scope, s)) <- Map.toList snapshots,
            Set.member n up,
            let relevant p = Set.member (scope, peerServiceId p) needed && Set.notMember (peerServiceId p) (snapUnread s),
            (peer, ps) <- Map.toList (Map.fromListWith (++) [(peerServiceId p, [p]) | p <- toList (snapSelf s) ++ snapPeers s, relevant p])
          ]
      newer a b = if fst a > fst b then a else b
      select name workload = do
        let checkPeers (scope, snapshot)
              | scope /= prefix workload = Left "mesh prefix changed"
              | Just own <- snapSelf snapshot, peerServiceId own /= service workload = Left "service ID changed"
              | otherwise = Right snapshot
            local why = Startup <$ logLine (name ++ " accepts local startup because " ++ why)
            require why = Ready (running name) <$ logLine (name ++ " requires mesh readiness on replacement because " ++ why)
            defer why = Background <$ logLine ("Skipping the deployment wait for " ++ name ++ " because " ++ why)
            peers = checkPeers <$> Map.lookup name snapshots
            members = Map.fromListWith (++) [(peerServiceId p, [p]) | Just (Right snapshot) <- [peers], p <- snapPeers snapshot]
            missing (peer, one) =
              let lacking ps
                    | one && any (\p -> peerPresent p && R.eligible (peerReadiness p)) ps = Nothing
                    | otherwise = unhealthy ps
                  reason = case Map.lookup peer members of
                    _ | Map.member name stopped, Just (_, ps) <- Map.lookup (prefix workload, peer) views -> lacking ps
                    Nothing -> Just "has no visible members"
                    Just ps | Set.member name up -> lacking ps
                    Just _ -> Nothing
               in (("dependency " ++ T.unpack (serviceIdText peer) ++ " ") ++) <$> reason
            siblings = Map.findWithDefault [] (service workload) members
            wasReady = Set.member name ready
        case peers of
          _ | Just why <- listToMaybe (mapMaybe missing (Map.toList (dependencies workload))) -> defer why
          _ | Just (link, _) <- find unavailable (Map.toList (links workload)) -> defer ("linked dependency " ++ link ++ " is unavailable")
          _ | not (checkReplacement workload) -> pure Startup
          _ | Set.member name previous && not (Map.member name units) -> local "systemd state is unavailable"
          _ | maybe False unitRunning (Map.lookup name units) && not wasReady -> local "the current invocation has no fresh passing health report"
          Just (Left why) -> local why
          _ | Just why <- unhealthy siblings -> local why
          _ | not (null siblings) -> require "all observed replicas are ready"
          _ | wasReady -> require "the local replica is ready and no siblings are visible"
          _ -> local "no running member or healthy cluster was observed"
  decisions <- Map.traverseWithKey select services
  let selected = Map.fromList [(name, old) | (name, Ready old) <- Map.toList decisions]
      detached = Set.fromList [name | (name, Background) <- Map.toList decisions]
  createDirectoryIfMissing False directory
  atomicWritePrivate path (encodeState 2 (selected, detached))
  unless (Set.null detached) $
    atomicWritePrivate "/run/nixos/activation-no-wait-list" (BS.pack (unlines [unit ++ ".service" | name <- Set.toList detached, unit <- name : foldMap dependents (Map.lookup name services)]))

-- The systemd unit runs after the local starts. Only a new invocation
-- needs to pass, and every sample must belong to the running process.
verify :: Int -> (Set.Set String -> IO (Set.Set String)) -> IO ()
verify seconds start = do
  (selected, background) <- fromMaybe mempty <$> readState 2 path :: IO Plan
  removeIfExists path
  detached <- start background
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
