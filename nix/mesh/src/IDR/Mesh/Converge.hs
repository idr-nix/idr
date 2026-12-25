{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

-- The agent's side of convergence for one workload: discovery, the desired
-- state derived from it, and handing that state to netd.
module IDR.Mesh.Converge (Shared (..), Scope (..), Converging, converge, snapshotDirectory, defaultMaxInstances) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM (STM, TVar, check, modifyTVar', orElse, readTVar, retry, writeTVar)
import Control.Monad (forever, guard, when)
import Data.ByteString (ByteString)
import Data.List (find, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing, listToMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Effectful
import Effectful.Concurrent (Concurrent, forkIO, threadDelay)
import Effectful.Concurrent.Async (async, cancel, mapConcurrently_, waitCatchSTM)
import Effectful.Concurrent.STM (atomically, newTVarIO, registerDelay)
import Effectful.Exception (finally, mask, onException, throwIO, trySync)
import Effectful.Reader.Static (Reader, ask, asks)
import IDR.Mesh.Common (atomicWriteWithMode, readOptionalFile)
import IDR.Mesh.Desired qualified as D
import IDR.Mesh.Effects (Log, logFailure)
import IDR.Mesh.Instance (Cluster (..), Registrar, clusterOf)
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.PSK qualified as PSK
import IDR.Mesh.PSK.Secret (PskHash)
import IDR.Mesh.PeerData
import IDR.Mesh.Peers (Discovery (Discovery), discover)
import IDR.Mesh.Probe (Target (..))
import IDR.Mesh.Proposals (submitProposals)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Sharing qualified as Sharing
import IDR.Mesh.Transport (Transport)
import IDR.Mesh.Transport qualified as Transport
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((<.>), (</>))

-- Host-wide inputs of every workload's desired state.
data Shared = Shared
  { -- The advertised public addresses, once collected.
    addresses :: TVar (Maybe [Text]),
    -- Bumped when the local transport changes, so endpoints are set again and
    -- WireGuard picks a new source address.
    transport :: TVar Int,
    unhealthy :: TVar (Set Target),
    -- The peer addresses each workload initiates to, for the prober.
    targets :: TVar (Map String [[Target]]),
    -- This machine's stable transport, once idr-connectivity provided one.
    machine :: TVar (Maybe Transport)
  }

-- What a workload's discovery follows. A change restarts it.
data Scope = Scope
  { mesh :: MeshPrefix,
    own :: ServiceId,
    declared :: [ServiceId],
    limits :: Map ServiceId Int,
    key :: PublicKey,
    -- Its WireGuard port.
    listenPort :: Int,
    -- The values its service shares, the peer values whose certificates it
    -- trusts, and the peer values it reads.
    shares :: [Text],
    trusts :: [(ServiceId, Text)],
    reading :: [(ServiceId, Text)]
  }
  deriving (Eq)

-- Retained snapshots survive an agent restart, so peers stay usable while
-- etcd is unreachable.
snapshotDirectory :: FilePath
snapshotDirectory = "/run/idr-mesh-agent/peers"

-- The configuration and host-wide state a workload's convergence reads.
type Converging es =
  (Reader Registrar :> es, Reader Shared :> es, Log :> es, Concurrent :> es, IOE :> es)

-- Sends the desired state whenever it changes, and again when a PSK switch
-- netd deferred may proceed, until cancelled. `switchAt` follows the
-- workload's netd status.
converge :: (Converging es) => NS.Workload -> Scope -> TVar (Maybe Integer) -> Eff es ()
converge ns scope switchAt = do
  liftIO (createDirectoryIfMissing True snapshotDirectory)
  snapshot <- newTVarIO Nothing
  -- Whether the current discovery attempt has read etcd.
  live <- newTVarIO False
  due <- newTVarIO False
  forTargets <- asks targets
  mapConcurrently_
    id
    [ discovering ns scope snapshot live,
      alarm switchAt due,
      send ns scope snapshot due Nothing,
      files ns scope snapshot live Nothing,
      transports ns scope snapshot Nothing,
      submitProposals (NS.serviceName ns) (mesh scope) (own scope) (shares scope)
    ]
    `finally` atomically (modifyTVar' forTargets (Map.delete (NS.serviceName ns)))

-- Discovery publishes each snapshot; it restarts five seconds after a failure.
discovering :: (Converging es) => NS.Workload -> Scope -> TVar (Maybe Snapshot) -> TVar Bool -> Eff es a
discovering ns scope snapshot live = forever $ do
  let name = NS.serviceName ns
      cache = snapshotDirectory </> name <.> "json"
      sharing = Set.fromList (map (own scope,) (shares scope) ++ trusts scope ++ reading scope)
      discovery = Discovery (mesh scope) (key scope) (own scope) (declared scope) sharing cache
  result <- trySync $ do
    Cluster {server} <- clusterOf (mesh scope)
    -- The first read of the peers is answered within a minute, or discovery
    -- starts anew: a request that etcd's proxy took before it reached etcd,
    -- as right after a machine started, may never be answered, and the
    -- workload would stay without its peers and their values. The attempt
    -- that is given up is ended apart from this thread, which does not wait
    -- for it: it may be closing a connection that does not answer either.
    answered <- newTVarIO False
    late <- registerDelay 60000000
    let overdue = do
          due <- readTVar late
          got <- readTVar answered
          check (due && not got)
    -- Masked from the attempt's start until its end is awaited, so that a
    -- worker that is cancelled in between does not leave its attempt behind.
    (attempt, outcome) <- mask $ \restore -> do
      attempt <- async (restore (discover server discovery (atomically . writeTVar snapshot . Just) (atomically (writeTVar answered True >> writeTVar live True))))
      outcome <- restore (atomically ((Just <$> waitCatchSTM attempt) `orElse` (Nothing <$ overdue))) `onException` forkIO (cancel attempt)
      pure (attempt, outcome)
    case outcome of
      Just ended -> either throwIO pure ended
      Nothing -> do
        _ <- forkIO (cancel attempt)
        liftIO (ioError (userError "etcd did not answer the first read of the peers within a minute"))
  -- A failed watch can leave the local declaration behind a deployment.
  -- Keep the peer snapshot, but suspend writes until the next read.
  atomically (writeTVar live False)
  either (logFailure (name ++ ": could not discover peers")) pure result
  threadDelay 5000000

-- Hands netd the shared values that the workload follows or trusts whenever
-- they change, retrying every five seconds. netd's files are unknown after a
-- failure, so the retry sends even unchanged values. netd applies a changed
-- configuration itself, also to a workload that no longer follows any. Once
-- discovery has read etcd, the values go again, as read from it: netd then
-- marks them fresh for the namespace that this convergence serves.
files :: (Converging es) => NS.Workload -> Scope -> TVar (Maybe Snapshot) -> TVar Bool -> Maybe (Map (ServiceId, Text) SharedValue, Set ServiceId, Map Text (Set Text), Bool) -> Eff es ()
files ns scope snapshot live sent
  | null (shares scope) && null (trusts scope) && null (reading scope) = pure ()
  | otherwise = do
      current@(values, unread, relied, fresh) <- atomically $ do
        found <- readTVar snapshot >>= maybe retry (\s -> (snapShared s,snapUnread s,snapRelied s,) <$> readTVar live)
        when (sent == Just found) retry
        pure found
      let delivery =
            Sharing.Delivery
              (mesh scope)
              (own scope)
              [Sharing.Delivered owner name (sharedRevision v) (sharedValue v) | ((owner, name), v) <- Map.toList values]
              (Set.toList unread)
              (Map.map Set.toList relied)
              (if fresh then Just (key scope) else Nothing)
      result <- trySync (liftIO (Netd.request (Netd.Deliver ns delivery)))
      case result of
        Right () -> files ns scope snapshot live (Just current)
        Left err -> do
          logFailure (NS.serviceName ns ++ ": could not deliver shared values") err
          threadDelay 5000000
          files ns scope snapshot live Nothing

-- Hands idr-connectivity the adverts of the machines that the workload reaches
-- at a stable address, whenever they change.
transports :: (Converging es) => NS.Workload -> Scope -> TVar (Maybe Snapshot) -> Maybe ByteString -> Eff es a
transports ns scope snapshot written = do
  let file = Transport.exportFile (NS.serviceName ns)
  -- An unchanged file is not replaced after a restart either.
  existing <- maybe (either (const Nothing) id <$> trySync (liftIO (readOptionalFile file))) (pure . Just) written
  contents <- atomically $ do
    s <- readTVar snapshot >>= maybe retry pure
    let peers = [(t, peerPort p, peerPresent p) | p <- usedPeers scope s, Just (Remote t) <- [peerMachine scope s p]]
        contents = Transport.encodeExport (listenPort scope) peers
    when (existing == Just contents) retry
    pure contents
  result <- trySync (liftIO (atomicWriteWithMode 0o644 file contents))
  case result of
    Right () -> transports ns scope snapshot (Just contents)
    Left err -> do
      logFailure (NS.serviceName ns ++ ": could not write the peers' machine transports") err
      threadDelay 5000000
      transports ns scope snapshot Nothing

-- Raises `due` once a deferred PSK switch may proceed, then waits until netd
-- has handled it. The time is in netd's status, so it survives a restart of
-- either process.
alarm :: (Converging es) => TVar (Maybe Integer) -> TVar Bool -> Eff es a
alarm switchAt due = forever $ do
  at <- atomically (readTVar switchAt >>= maybe retry pure)
  now <- liftIO getPOSIXTime
  elapsed <- registerDelay (max 0 (ceiling ((fromInteger at - now) * 1000000)))
  let moved = readTVar switchAt >>= check . (/= Just at)
  atomically (moved `orElse` (readTVar elapsed >>= check >> writeTVar due True))
  -- netd normally publishes another time or none. If it keeps this one, for
  -- example after a clock step, the alarm arms again after five seconds.
  settled <- registerDelay 5000000
  atomically (moved `orElse` (readTVar settled >>= check))

-- Hands each new desired state to netd, retrying every five seconds. netd's
-- state is unknown after a failure, so the retry sends even an unchanged
-- state.
send ::
  (Converging es) =>
  NS.Workload ->
  Scope ->
  TVar (Maybe Snapshot) ->
  TVar Bool ->
  Maybe (D.Desired, Int) ->
  Eff es a
send ns scope snapshot due sent = do
  shared <- ask
  (desired, epoch, initiated) <- atomically (nextDesired scope shared snapshot due sent)
  atomically (modifyTVar' (targets shared) (Map.insert (NS.serviceName ns) initiated))
  result <- trySync (liftIO (Netd.request (Netd.Desired ns desired)))
  case result of
    Right () -> send ns scope snapshot due (Just (desired, epoch))
    Left err -> do
      logFailure (NS.serviceName ns ++ ": could not apply the desired state") err
      threadDelay 5000000
      send ns scope snapshot due Nothing

-- Waits until the desired state or the transport epoch differs from what was
-- sent last, or a deferred switch is due, and returns it with the peer
-- addresses to probe.
nextDesired ::
  Scope ->
  Shared ->
  TVar (Maybe Snapshot) ->
  TVar Bool ->
  Maybe (D.Desired, Int) ->
  STM (D.Desired, Int, [[Target]])
nextDesired scope shared snapshot due sent = do
  current <- readTVar snapshot >>= maybe retry pure
  inbound <- maybe True (not . null) <$> readTVar (addresses shared)
  failing <- readTVar (unhealthy shared)
  epoch <- readTVar (transport shared)
  let desired = desiredState scope inbound failing current
  again <- readTVar due
  when (sent == Just (desired, epoch) && not again) retry
  writeTVar due False
  pure (desired, epoch, initiatedTargets scope inbound current)

-- A pure function of the snapshot, the health set and whether the host
-- accepts inbound handshakes. Each end decides the PSK from its own published
-- advert and the peer's advert for this service, both read at one revision.
desiredState :: Scope -> Bool -> Set Target -> Snapshot -> D.Desired
desiredState scope inbound failing s =
  D.Desired
    { D.revision = snapRevision s,
      D.published = foldMap peerAdverts self,
      D.localName = (,) <$> (peerInstanceId <$> self) <*> (self >>= peerInstanceName),
      D.peers = map peer (sortOn peerSlot (usedPeers scope s))
    }
  where
    self = snapSelf s
    peer p =
      D.Peer
        { D.service = peerServiceId p,
          D.instanceId = peerInstanceId p,
          D.instanceName = peerInstanceName p,
          D.publicKey = peerPublicKey p,
          D.accepts = accepts scope p,
          D.agreed = agreed scope s p,
          D.present = peerPresent p && any peerPresent self,
          D.endpoint = endpoint p,
          D.contact = contact p,
          D.weight = Just (peerWeight p),
          D.readiness = Just (peerReadiness p)
        }
    stable p = case peerMachine scope s p of
      Just Local -> Just (D.Direct "::1" (peerPort p))
      Just (Remote t) -> Just (D.ViaMachine (Transport.identity t) (peerPort p))
      Nothing -> Nothing
    -- At stable addresses both ends open the session, and the keys only decide
    -- which one starts over when an address moves. Otherwise the initiator
    -- uses the first healthy of the peer's probed addresses, or the first
    -- when none is healthy; the other end learns the return endpoint.
    endpoint p = case stable p of
      Just to -> to <$ guard (precedes (key scope) p)
      Nothing -> do
        guard (initiates inbound (key scope) p)
        let healthy a = Set.notMember (Target a (peerHealthPort p)) failing
        address <- find healthy (probed p) <|> listToMaybe (probed p)
        pure (D.Direct address (peerPort p))
    -- The two ends install each other independently. WireGuard drops the
    -- initiator's handshake when it comes before the other end has the peer,
    -- and repeats it only after five seconds. Until then the other end has no
    -- endpoint, and its own packets are refused instead of queued. With the
    -- peer's first address, they open the session themselves.
    contact p = case stable p of
      Just to -> to <$ guard (not (precedes (key scope) p))
      Nothing -> do
        guard (not (initiates inbound (key scope) p))
        address <- listToMaybe (probed p)
        pure (D.Direct address (peerPort p))

-- The PSK for a peer. It needs this end's advert for the peer's service and
-- the peer's advert for this one.
agreed :: Scope -> Snapshot -> Peer -> Maybe PskHash
agreed scope s p = do
  ours <- snapSelf s >>= advertFor (peerServiceId p)
  theirs <- advertFor (own scope) p
  PSK.agreed (key scope, ours) (peerPublicKey p, theirs)

data PeerMachine = Local | Remote Transport

-- Both registrations and their PSK agreement are read at one revision.
-- Local WireGuard sockets share the transport namespace even when the
-- workloads do not. Their public address may belong to a router.
peerMachine :: Scope -> Snapshot -> Peer -> Maybe PeerMachine
peerMachine scope s p = do
  ours <- snapSelf s >>= peerTransport
  theirs <- peerTransport p
  _ <- agreed scope s p
  pure (if Transport.sameMachine ours theirs then Local else Remote theirs)

-- A workload uses at most this many instances of a peer service unless it
-- declares another limit, so that a flood of registrations costs it a bounded
-- number of WireGuard peers and probes.
defaultMaxInstances :: Int
defaultMaxInstances = 4096

-- A registration that does not declare us cannot carry any traffic.
-- Prefer mutual peers and then those accepting new work. Keep an extra
-- tunnel for an instance that loses its place while draining, up to
-- twice the configured limit.
usedPeers :: Scope -> Snapshot -> [Peer]
usedPeers scope s = concatMap keep (Map.toList (Map.fromListWith (++) [(peerServiceId p, [p]) | p <- snapPeers s]))
  where
    keep (service, ps) = chosen ++ extra
      where
        limit = max 0 (Map.findWithDefault defaultMaxInstances service (limits scope))
        -- Only one instance per ID, even across a machine restore.
        instances = Map.elems (Map.fromListWith better [(peerInstanceId p, p) | p <- ps])
        better a b = if order a <= order b then a else b
        order p = (not (accepts scope p), not (serving p), not (peerPresent p), older p)
        older p = (peerRevision p, peerSlot p)
        serving = R.eligible . peerReadiness
        (chosen, rest) = splitAt limit (sortOn order instances)
        extra = take limit [p | p <- rest, R.state (peerReadiness p) == "draining"]

-- The addresses of an instance that are probed and tried, at most four of those
-- it advertises.
probed :: Peer -> [Text]
probed = take 4 . peerAddresses

accepts :: Scope -> Peer -> Bool
accepts scope p = Map.member (own scope) (peerAdverts p)

-- The addresses, in priority order, of every accepting peer this end initiates
-- to directly.
initiatedTargets :: Scope -> Bool -> Snapshot -> [[Target]]
initiatedTargets scope inbound s =
  [ map (`Target` peerHealthPort p) (probed p)
  | p <- usedPeers scope s,
    accepts scope p,
    isNothing (peerMachine scope s p),
    initiates inbound (key scope) p
  ]
