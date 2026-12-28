{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE RecordWildCards #-}

-- What the daemon measures of itself: a metrics file for the collector and a
-- trace of each change. Labels and attributes come from the closed types
-- below, so no address, key or name of a peer can leave through them. Without
-- a collector on the machine nothing is recorded.
module IDR.Connectivity.Telemetry
  ( Telemetry,
    withTelemetry,
    enabled,
    Tier (..),
    Family (..),
    Path (..),
    PeerState (..),
    stateName,
    setPeer,
    Operation (..),
    Stage (..),
    Step (..),
    Trigger (..),
    Failure (..),
    Outcome (..),
    Attribute (..),
    Span,
    operation,
    stage,
    attempt,
    begin,
    child,
    finish,
    Direction (..),
    Drop (..),
    Probe (..),
    traffic,
    dhtTraffic,
    DhtResult (..),
    dhtResult,
    RecoveryAction (..),
    recovery,
    enqueued,
    dequeued,
    dispatched,
    dropped,
    addressConflict,
    unsettled,
    probed,
    notified,
    allocations,
    rendezvous,
    RelayMode (..),
    relayMode,
    backlog,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Exception (SomeAsyncException, SomeException, catch, fromException, mask, throwIO)
import Control.Monad (forM_, when)
import Data.ByteString.Char8 qualified as B
import Data.Char (isUpper, toLower)
import Data.IORef
import Data.Ix (Ix (range))
import Data.List (intercalate)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, isNothing, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime, getMonotonicTimeNSec)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Connectivity.Telemetry.Counters
import IDR.Connectivity.Telemetry.Otlp qualified as Otlp
import System.Environment (lookupEnv)
import System.Random (randomIO)

data Tier = Lan | Public | Punched | Relay
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Family = IPv4 | IPv6
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Path = Path {tier :: Tier, family :: Family}
  deriving (Show, Eq, Ord, Bounded, Ix)

-- A round of work with an end. Another try is another operation.
data Operation = Discovery | Establishment | Recheck | Handover | Reconciliation | DhtLookup | DhtPublish
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Stage
  = Discover
  | Resolve
  | DhtBootstrap
  | DhtGet
  | DhtPut
  | Authenticate
  | Allocate
  | CheckPeer
  | ConfirmTraffic
  | UpdateRoutes
  | UpdateMtu
  | UpdateFirewall
  | WaitBatch
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Step = Stage Stage | Attempt Path

data Trigger = Started | LinkChanged | AddressChanged | RouteChanged | PeerChanged | SettingsChanged | Timer | GatewayChanged | Resumed
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

-- A timeout does not prove filtering, so no reason claims it.
data Failure = TimedOut | Unreachable | Tls | Authentication | Quota | Internal | Refused | InvalidResponse
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Outcome = Succeeded | Failed Failure | Cancelled

data Attribute = Affected Int | Cause Trigger | From Path | To Path | Mtu Int | Carrier RelayMode

data RelayMode = OverUdp | OverDtls | OverTls deriving (Show, Eq, Ord, Bounded, Enum, Ix)

data Direction = Receive | Transmit
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data RecoveryAction = MappingRefresh | AlternateCheck | AlternateMapping | RelayRetry | RelayMatch
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data DhtResult = Published | Found | NoRecord | InvalidRecord | Rejected | Offline
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Drop = QueueFull | Expired | NoPath | Oversized | SendFailed | Forbidden
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Probe = Sent | Answered
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Verdict = Success | Failure | GivenUp
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Switch = Switch Tier Tier
  deriving (Show, Eq, Ord, Bounded, Ix)

data Wait = FirstPath | Recovery
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Gauge = Queued | Allocations | Rendezvous | WaitingPackets | OldestPacketNanos | LastConflictNanos | Unsettled
  deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Telemetry = Off | On Live

data Live = Live
  { packets :: Table (Direction, Path),
    bytes :: Table (Direction, Path),
    dhtPackets :: Table Direction,
    dhtBytes :: Table Direction,
    dhtResults :: Table (Family, (Operation, DhtResult)),
    recoveries :: Table RecoveryAction,
    drops :: Table Drop,
    probes :: Table (Path, Probe),
    notices :: Table Trigger,
    gauges :: Table Gauge,
    modes :: Table RelayMode,
    switches :: Table Switch,
    failures :: Table (Tier, Failure),
    attempts :: Table (Path, Verdict),
    operations :: Table (Operation, Verdict),
    affected :: Table Operation,
    stages :: Table (Stage, Verdict),
    stageTimes :: Table Stage,
    queueDelay :: Histogram (),
    waits :: Histogram Wait,
    attemptTimes :: Histogram Tier,
    operationTimes :: Histogram Operation,
    peers :: IORef (Map Text Peer),
    -- Operations in progress and when they began.
    open :: IORef (Map Word64 Double),
    exporter :: Maybe Otlp.Exporter
  }

withTelemetry :: (Telemetry -> IO a) -> IO a
withTelemetry use =
  lookupEnv "IDR_CONNECTIVITY_METRICS" >>= \case
    Nothing -> use Off
    Just file -> do
      exporter <- lookupEnv "IDR_CONNECTIVITY_OTLP_SOCKET" >>= traverse (Otlp.newExporter "idr-connectivity")
      live <- newLive exporter
      withAsync (publish live file) $ \_ ->
        maybe id (\e run -> withAsync (Otlp.run e) (const run)) exporter (use (On live))

newLive :: Maybe Otlp.Exporter -> IO Live
newLive exporter = do
  packets <- newTable
  bytes <- newTable
  dhtPackets <- newTable
  dhtBytes <- newTable
  dhtResults <- newTable
  recoveries <- newTable
  drops <- newTable
  probes <- newTable
  notices <- newTable
  gauges <- newTable
  set gauges Rendezvous (-1)
  modes <- newTable
  switches <- newTable
  failures <- newTable
  attempts <- newTable
  operations <- newTable
  affected <- newTable
  stages <- newTable
  stageTimes <- newTable
  queueDelay <- newHistogram (map (* 100000) [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 10000])
  let control = map (* 1000000) [10, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000, 60000]
  waits <- newHistogram control
  attemptTimes <- newHistogram control
  operationTimes <- newHistogram control
  peers <- newIORef M.empty
  open <- newIORef M.empty
  pure Live {..}

-- Packet paths

enabled :: Telemetry -> Bool
enabled Off = False
enabled (On _) = True

whenOn :: Telemetry -> (Live -> IO ()) -> IO ()
whenOn (On live) act = act live
whenOn Off _ = pure ()
{-# INLINE whenOn #-}

traffic :: Telemetry -> Direction -> Path -> Int -> Int -> IO ()
traffic t direction path count size = whenOn t $ \l -> add l.packets (direction, path) count >> add l.bytes (direction, path) size
{-# INLINE traffic #-}

dhtTraffic :: Telemetry -> Direction -> Int -> IO ()
dhtTraffic t direction size = whenOn t $ \l -> add l.dhtPackets direction 1 >> add l.dhtBytes direction size

dhtResult :: Telemetry -> Family -> Operation -> DhtResult -> IO ()
dhtResult t family operation' result = whenOn t $ \l -> add l.dhtResults (family, (operation', result)) 1

recovery :: Telemetry -> RecoveryAction -> IO ()
recovery t action = whenOn t $ \l -> add l.recoveries action 1

enqueued :: Telemetry -> IO ()
enqueued t = whenOn t $ \l -> add l.gauges Queued 1
{-# INLINE enqueued #-}

dequeued :: Telemetry -> Int -> IO ()
dequeued t count = whenOn t $ \l -> add l.gauges Queued (negate count)
{-# INLINE dequeued #-}

-- Control packets wait deliberately for a batch. Measure service traffic
-- independently so that this wait cannot disguise or trigger a delay alert.
dispatched :: Telemetry -> Word64 -> IO ()
dispatched t arrival = whenOn t $ \l -> do
  now <- getMonotonicTimeNSec
  observe l.queueDelay () (fromIntegral (now - arrival))
{-# INLINE dispatched #-}

dropped :: Telemetry -> Drop -> Int -> IO ()
dropped t reason count = whenOn t $ \l -> add l.drops reason count
{-# INLINE dropped #-}

addressConflict :: Telemetry -> IO ()
addressConflict t = whenOn t $ \l -> getMonotonicTime >>= set l.gauges LastConflictNanos . nanos

unsettled :: Telemetry -> Bool -> IO ()
unsettled t pending = whenOn t $ \l -> set l.gauges Unsettled (fromEnum pending)

probed :: Telemetry -> Path -> Probe -> Int -> IO ()
probed t path result count = whenOn t $ \l -> add l.probes (path, result) count
{-# INLINE probed #-}

-- Each event before events are coalesced, to compare with the operations.
notified :: Telemetry -> Trigger -> IO ()
notified t trigger = whenOn t $ \l -> add l.notices trigger 1

allocations :: Telemetry -> Int -> IO ()
allocations t held = whenOn t $ \l -> set l.gauges Allocations held

rendezvous :: Telemetry -> Bool -> IO ()
rendezvous t connected = whenOn t $ \l -> set l.gauges Rendezvous (fromEnum connected)

relayMode :: Telemetry -> Maybe RelayMode -> IO ()
relayMode t selected = whenOn t $ \l ->
  forM_ [minBound .. maxBound] $ \mode -> set l.modes mode (if Just mode == selected then 1 else 0)

backlog :: Telemetry -> Int -> Double -> IO ()
backlog t count age = whenOn t $ \l -> do
  set l.gauges WaitingPackets count
  set l.gauges OldestPacketNanos (nanos age)

-- Requested machines

-- Idle: a path that worked and carries nothing, about which nothing is known.
data PeerState = Idle | Connecting | Unavailable | Connected Path
  deriving (Eq)

stateName :: PeerState -> Text
stateName Idle = "idle"
stateName Connecting = "connecting"
stateName Unavailable = "unavailable"
stateName (Connected path) = T.pack (intercalate "/" (map snd (labels path)))

data Peer = Peer
  { state :: PeerState,
    -- Since when it has had no path.
    outage :: Maybe Double,
    lastPath :: Maybe Path,
    -- The latest four times it changed or regained its path.
    changes :: [Double]
  }

-- Records the state of a requested machine, or that it is no longer requested.
setPeer :: Telemetry -> Text -> Maybe PeerState -> IO ()
setPeer t key next = whenOn t $ \l -> do
  now <- getMonotonicTime
  previous <- atomicModifyIORef' l.peers $ \known ->
    let old = M.findWithDefault (Peer Idle Nothing Nothing []) key known
     in (maybe (M.delete key known) (\s -> M.insert key (step now s old) known) next, old)
  case next of
    Just (Connected path) -> do
      forM_ previous.outage $ \since ->
        observe l.waits (if isNothing previous.lastPath then FirstPath else Recovery) (nanos (now - since))
      forM_ previous.lastPath $ \from ->
        when (from /= path) $ add l.switches (Switch from.tier path.tier) 1
    _ -> pure ()

step :: Double -> PeerState -> Peer -> Peer
step now next old = case next of
  Connected path ->
    let moved = isJust old.lastPath && (isJust old.outage || old.lastPath /= Just path)
     in Peer next Nothing (Just path) (if moved then take 4 (now : old.changes) else old.changes)
  Idle -> old {state = next, outage = Nothing}
  _ -> old {state = next, outage = old.outage <|> Just now}

unstable :: Double -> Peer -> Bool
unstable now peer = length peer.changes == 4 && all (> now - 600) peer.changes

-- Operations

data Span
  = Silent
  | Span
      { live :: Live,
        trace :: (Word64, Word64),
        ident :: Word64,
        parent :: Maybe Word64,
        kind :: Kind,
        since :: Double
      }

data Kind = Root Operation [Attribute] | Step Step

begin :: Telemetry -> Operation -> [Attribute] -> Double -> IO Span
begin Off _ _ _ = pure Silent
begin (On live) op attributes since = do
  trace <- (,) <$> randomIO <*> randomIO
  ident <- randomIO
  atomicModifyIORef' live.open $ \m -> (M.insert ident since m, ())
  pure Span {parent = Nothing, kind = Root op attributes, ..}

child :: Span -> Step -> Double -> IO Span
child Silent _ _ = pure Silent
child s next since = do
  ident <- randomIO
  pure Span {live = s.live, trace = s.trace, parent = Just s.ident, kind = Step next, ..}

finish :: Span -> Outcome -> IO ()
finish Silent _ = pure ()
finish s outcome = do
  now <- getMonotonicTime
  let l = s.live
      took = nanos (now - s.since)
  case s.kind of
    Root op attributes -> do
      atomicModifyIORef' l.open $ \m -> (M.delete s.ident m, ())
      add l.operations (op, verdict) 1
      add l.affected op (sum [n | Affected n <- attributes])
      observe l.operationTimes op took
    Step (Stage at) -> add l.stages (at, verdict) 1 >> add l.stageTimes at took
    Step (Attempt path) -> do
      add l.attempts (path, verdict) 1
      observe l.attemptTimes path.tier took
      case outcome of
        Failed reason -> add l.failures (path.tier, reason) 1
        _ -> pure ()
  forM_ l.exporter $ \e ->
    Otlp.enqueue e $
      Otlp.Span
        { trace = s.trace,
          ident = s.ident,
          parent = s.parent,
          name = "connectivity." <> title s.kind,
          started = s.since,
          ended = now,
          succeeded = case outcome of
            Succeeded -> Just True
            Failed _ -> Just False
            Cancelled -> Nothing,
          attributes = details s.kind ++ [("reason", Otlp.Name (text reason)) | Failed reason <- [outcome]]
        }
  where
    verdict = case outcome of
      Succeeded -> Success
      Failed _ -> Failure
      Cancelled -> GivenUp
    title = \case
      Root op _ -> text op
      Step (Stage at) -> text at
      Step (Attempt _) -> "attempt"
    details = \case
      Root _ attributes -> concatMap attribute attributes
      Step (Stage _) -> []
      Step (Attempt path) -> on "" path
    attribute = \case
      Affected n -> [("affected", Otlp.Number n)]
      Cause trigger -> [("cause", Otlp.Name (text trigger))]
      From path -> on "from." path
      To path -> on "to." path
      Mtu n -> [("mtu_limit", Otlp.Number n)]
      Carrier mode -> [("transport", Otlp.Name (text mode))]
    on prefix path = [(prefix <> T.pack key, Otlp.Name (T.pack value)) | (key, value) <- labels path]
    text :: (Show a) => a -> Text
    text = T.pack . snake . show

operation :: Telemetry -> Operation -> [Attribute] -> (a -> Outcome) -> (Span -> IO a) -> IO a
operation t op attributes = around (getMonotonicTime >>= begin t op attributes)

stage :: Span -> Stage -> (a -> Outcome) -> (Span -> IO a) -> IO a
stage s at = around (getMonotonicTime >>= child s (Stage at))

attempt :: Span -> Path -> (a -> Outcome) -> (Span -> IO a) -> IO a
attempt s path = around (getMonotonicTime >>= child s (Attempt path))

around :: IO Span -> (a -> Outcome) -> (Span -> IO a) -> IO a
around start judge act = mask $ \restore -> do
  s <- start
  result <-
    restore (act s) `catch` \e -> do
      finish s (if cancelled e then Cancelled else Failed Internal)
      throwIO e
  finish s (judge result)
  pure result
  where
    cancelled :: SomeException -> Bool
    cancelled e = isJust (fromException e :: Maybe SomeAsyncException)

nanos :: Double -> Int
nanos seconds = max 0 (round (seconds * 1e9))

-- The metrics file

-- Telemetry copies the file every 10 seconds.
publish :: Live -> FilePath -> IO ()
publish l file = go True
  where
    go healthy = do
      result <- trySync $ do
        target <- File.privateFile file
        render l >>= File.write File.Atomic (Just 0o600) target . B.pack . unlines
      case result of
        Left err | healthy -> logLine ("Cannot write metrics: " ++ describe err)
        _ -> pure ()
      threadDelay 10000000
      go (either (const False) (const True) result)

render :: Live -> IO [String]
render l = do
  now <- getMonotonicTime
  known <- M.elems <$> readIORef l.peers
  running <- M.elems <$> readIORef l.open
  spans <- traverse Otlp.stats l.exporter
  cpu <- trySync cpuSeconds
  let oldest since = if null since then 0 else now - minimum since
      paths = M.fromListWith (+) [(path, 1 :: Int) | Peer {state = Connected path} <- known]
      inState s = length (filter ((== s) . (.state)) known)
      fixed =
        [ metric "gauge" "requested_peers" "Requested machines by state." $
            [ ([("state", name)], show n)
            | (name, n) <- [("connected", sum paths), ("connecting", inState Connecting), ("unavailable", inState Unavailable), ("idle", inState Idle)]
            ],
          metric "gauge" "active_paths" "Requested machines by the path in use." [(labels path, show (M.findWithDefault 0 path paths)) | path <- range (minBound, maxBound)],
          metric "gauge" "longest_outage_seconds" "How long a requested machine has had no path, at most." [([], show (oldest (mapMaybe (.outage) known)))],
          metric "gauge" "unstable_peers" "Requested machines whose path changed or returned four times within ten minutes." [([], show (length (filter (unstable now) known)))],
          metric "gauge" "oldest_operation_seconds" "Age of the oldest unfinished operation." [([], show (oldest running))]
        ]
          ++ [metric "counter" "cpu_seconds_total" "CPU time of the daemon and its children." [([], show used)] | Right used <- [cpu]]
          ++ concat
            [ [ metric "gauge" "trace_queue_spans" "Spans waiting for the collector." [([], show s.waiting)],
                metric "counter" "trace_spans_sent_total" "Spans that the collector took." [([], show s.exported)],
                metric "counter" "trace_spans_lost_total" "Spans dropped before the collector took them." [([("reason", snake (show loss))], show n) | (loss, n) <- s.losses]
              ]
            | Just s <- [spans]
            ]
  counted <-
    sequence
      [ table "counter" "traffic_packets_total" "Packets carried between machines." l.packets,
        table "counter" "traffic_bytes_total" "Bytes carried between machines." l.bytes,
        table "counter" "dht_packets_total" "UDP packets for DHT rendezvous." l.dhtPackets,
        table "counter" "dht_bytes_total" "UDP payload bytes for DHT rendezvous." l.dhtBytes,
        table "counter" "dht_results_total" "DHT traversal results by address family." l.dhtResults,
        table "counter" "recovery_actions_total" "Actions taken to recover machine paths." l.recoveries,
        table "counter" "probes_total" "Path probes by result." l.probes,
        table "counter" "path_switches_total" "Changes of a machine's path, also within a tier." l.switches,
        table "counter" "attempts_total" "Attempts to establish a TURN allocation." l.attempts,
        table "counter" "attempt_failures_total" "Failed TURN allocation attempts by reason." l.failures,
        table "counter" "operations_total" "Finished operations." l.operations,
        table "counter" "operation_peers_total" "Machines that operations affected." l.affected,
        table "counter" "stages_total" "Finished stages of operations." l.stages,
        seconds "stage_seconds_total" "Time in stages, concurrent ones added up." l.stageTimes,
        histogram "queue_delay_seconds" "Time that packets spent in the send queue." l.queueDelay,
        histogram "path_wait_seconds" "Time that requested machines had no path, once they got one." l.waits,
        histogram "attempt_seconds" "Duration of attempts to use a path." l.attemptTimes,
        histogram "operation_seconds" "Duration of operations." l.operationTimes
      ]
  always <- sequence [whole "drops_total" "Packets dropped." l.drops, whole "notifications_total" "Events before coalescing." l.notices]
  held <- M.fromList <$> cells l.gauges
  carriers <- cells l.modes
  let lastConflict = held M.! LastConflictNanos
      levels =
        [ metric "gauge" "reconciliation_pending" "The last reconciliation failed or is still waiting for the network manager." [([], show (held M.! Unsettled))],
          metric "gauge" "address_conflict" "An introduction or saved peer conflicted with a transport address in the last five minutes." [([], if lastConflict > 0 && nanos now - lastConflict < nanos 300 then "1" else "0")],
          metric "gauge" "queue_packets" "Service packets waiting to be sent." [([], show (held M.! WaitingPackets))],
          metric "gauge" "check_queue_packets" "Control packets waiting to be checked." [([], show (max 0 (held M.! Queued)))],
          metric "gauge" "oldest_packet_seconds" "Age of the oldest service packet waiting to be sent." [([], show (fromIntegral (held M.! OldestPacketNanos) / 1e9 :: Double))],
          metric "gauge" "relay_transport" "Transport of the active local TURN allocation." [(named "transport" mode, show count) | (mode, count) <- carriers],
          metric "gauge" "relay_allocations" "Allocations held on TURN servers." [([], show (held M.! Allocations))]
        ]
          ++ [metric "gauge" "rendezvous_connected" "Whether the configured NATS connection is up." [([], show n)] | let n = held M.! Rendezvous, n >= 0]
  pure (concat (fixed ++ levels ++ always ++ counted))
  where
    -- Most paths, stages and reasons never occur on a machine. Leave
    -- their series out until they do.
    table kind name help values = metric kind name help . map row . filter ((/= 0) . snd) <$> cells values
    whole name help values = metric "counter" name help . map row <$> cells values
    seconds name help values = metric "counter" name help . map (\(i, n) -> (labels i, show (inSeconds n))) . filter ((/= 0) . snd) <$> cells values
    row (i, n) = (labels i, show n)

    histogram name help values = do
      found <- filter ((/= 0) . (.count) . snd) <$> distributions values
      pure $
        if null found
          then []
          else
            header "histogram" name help
              ++ concat
                [ [sample (name ++ "_bucket") (labels i ++ [("le", show (inSeconds bound))]) (show n) | (bound, n) <- d.below]
                    ++ [ sample (name ++ "_bucket") (labels i ++ [("le", "+Inf")]) (show d.count),
                         sample (name ++ "_sum") (labels i) (show (inSeconds d.total)),
                         sample (name ++ "_count") (labels i) (show d.count)
                       ]
                | (i, d) <- found
                ]

    metric :: String -> String -> String -> [([(String, String)], String)] -> [String]
    metric _ _ _ [] = []
    metric kind name help rows = header kind name help ++ [sample name at value | (at, value) <- rows]
    header kind name help = ["# HELP idr_connectivity_" ++ name ++ " " ++ help, "# TYPE idr_connectivity_" ++ name ++ " " ++ kind]
    sample name at value = "idr_connectivity_" ++ name ++ braces at ++ " " ++ value
    braces [] = ""
    braces at = "{" ++ intercalate "," [key ++ "=" ++ show value | (key, value) <- at] ++ "}"

inSeconds :: Int -> Double
inSeconds n = fromIntegral n / 1e9

-- The unit's control group also counts children that still run, which the
-- process times leave out until they are reaped.
cpuSeconds :: IO Double
cpuSeconds = do
  groups <- B.lines <$> B.readFile "/proc/self/cgroup"
  path <- maybe (fail "no control group") pure (firstJust (B.stripPrefix "0::") groups)
  usage <- B.lines <$> B.readFile ("/sys/fs/cgroup" ++ B.unpack path ++ "/cpu.stat")
  maybe (fail "no usage_usec in cpu.stat") (pure . (/ 1e6) . fromIntegral . fst) (firstJust (B.stripPrefix "usage_usec ") usage >>= B.readInt)
  where
    firstJust f xs = case mapMaybe f xs of
      x : _ -> Just x
      [] -> Nothing

-- Labels

class Labels a where
  labels :: a -> [(String, String)]

instance Labels () where labels _ = []

instance (Labels a, Labels b) => Labels (a, b) where labels (a, b) = labels a ++ labels b

instance Labels Tier where labels = named "tier"

instance Labels Path where
  labels path = labels path.tier ++ [("family", map toLower (show path.family))]

instance Labels Switch where
  labels (Switch from to) = named "from" from ++ named "to" to

instance Labels Direction where labels = named "direction"

instance Labels Family where labels value = [("family", map toLower (show value))]

instance Labels DhtResult where labels = named "result"

instance Labels RecoveryAction where labels = named "action"

instance Labels Drop where labels = named "reason"

instance Labels Failure where labels = named "reason"

instance Labels Probe where labels = named "result"

instance Labels Verdict where labels = named "outcome"

instance Labels Trigger where labels = named "trigger"

instance Labels Operation where labels = named "operation"

instance Labels Stage where labels = named "stage"

instance Labels Wait where labels = named "kind"

named :: (Show a) => String -> a -> [(String, String)]
named key value = [(key, snake (show value))]

snake :: String -> String
snake = drop 1 . concatMap (\c -> if isUpper c then ['_', toLower c] else [c])
