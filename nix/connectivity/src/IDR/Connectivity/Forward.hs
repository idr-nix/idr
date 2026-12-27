{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Forward
  ( Forwarder,
    withForwarder,
    replace,
    input,
    measure,
    telemetry,
    pending,
    takeChecks,
    takeActivity,
  )
where

import Control.Concurrent.STM
import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef
import Data.IP (IP)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import Data.Word (Word16, Word64)
import IDR.Connectivity.Check (control)
import IDR.Connectivity.Datagram qualified as D
import IDR.Connectivity.Local (LocalNetwork, onLink)
import IDR.Connectivity.Server (Origin (..), Transport, sendFrom)
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import MAlonzo.Code.Choice qualified as Policy

data Binding = Binding Route Origin T.Path

data Table = Table (Map IP Binding) (Map Origin Binding)

type ProbeQueue = TBQueue (Double, Origin, Maybe IP, ByteString)

type Replies = Map (Identity, Word16, Word16) Double

data Context = Context
  { transport :: Transport,
    self :: Pair,
    current :: IORef Table,
    replies :: IORef Replies,
    activity :: IORef (Map Identity Activity),
    metrics :: T.Telemetry
  }

data Forwarder = Forwarder Context D.Tunnel ProbeQueue (IORef D.Stats)

withForwarder :: Int -> Transport -> Pair -> T.Telemetry -> (Forwarder -> IO a) -> IO a
withForwarder maximumPeers transport local metrics use = do
  context <- Context transport local <$> newIORef (Table M.empty M.empty) <*> newIORef M.empty <*> newIORef M.empty <*> pure metrics
  -- Both ends can initiate at once. Leave room for a full round of
  -- replies during a cold start, bounded even for unverified senders.
  q <- newTBQueueIO (fromIntegral (max 1024 (min 16384 (2 * maximumPeers))))
  D.withTunnel device (outgoing context) $ \tunnel -> do
    stats <- newIORef =<< D.stats tunnel
    use (Forwarder context tunnel q stats)

pending :: Forwarder -> STM ()
pending (Forwarder _ _ q _) = isEmptyTBQueue q >>= check . not

takeChecks :: Forwarder -> STM [(Double, Origin, Maybe IP, ByteString)]
takeChecks (Forwarder _ _ q _) = flushTBQueue q

takeActivity :: Forwarder -> IO (Map Identity Activity)
takeActivity (Forwarder context _ _ _) = atomicModifyIORef' context.activity (\m -> (M.empty, m))

telemetry :: LocalNetwork -> Path -> IP -> T.Path
telemetry net route ip = T.Path tier (if isV6 ip then T.IPv6 else T.IPv4)
  where
    tier = case route of
      Relay {} -> T.Relay
      Punched _ -> T.Punched
      Direct c -> if onLink net c.address then T.Lan else T.Public

replace :: Forwarder -> LocalNetwork -> [Route] -> IO ()
replace (Forwarder context _ _ _) network routes = do
  let binding r dest = Binding r dest (telemetry network r.path r.physical.address)
      via r = case r.path of
        Direct _ -> []
        Punched to -> [UDP to]
        Relay lease to -> [ViaTurn lease to]
      candidates = M.fromListWith (++) [(dest, [binding r dest]) | r <- routes, dest <- via r]
      -- A NAT mapping or relay address can be reassigned while an old
      -- mesh peer is retained. Keep a lone last-known path, but never
      -- guess between owners or send one machine's traffic to another.
      owner [b] = Just b
      owner bs = case [b | b@(Binding r _ _) <- bs, r.confirmed] of
        [b] -> Just b
        _ -> Nothing
      incomingRoutes = M.mapMaybe owner candidates
      outgoingRoutes = M.fromList [(selected r, b) | b@(Binding r _ _) <- M.elems incomingRoutes]
  atomicWriteIORef context.current (Table outgoingRoutes incomingRoutes)

-- Only dynamically chosen return ports need state. A request authorizes
-- the reply on that port, for that machine and listener, for a short time.
remember :: Context -> (Identity, Word16, Word16) -> Double -> IO ()
remember ctx tuple now = do
  cache <- readIORef ctx.replies
  when (M.findWithDefault 0 tuple cache < now + 60 && (M.size cache < 65536 || M.member tuple cache)) $
    atomicModifyIORef' ctx.replies (\m -> (M.insert tuple (now + 120) m, ()))

record :: Context -> Identity -> Word16 -> Bool -> IO ()
record ctx ident port received = do
  events <- readIORef ctx.activity
  let Activity sent replies = M.findWithDefault quiet ident events
  unless (S.member port (if received then replies else sent)) $
    atomicModifyIORef' ctx.activity $ \m ->
      let Activity tx rx = M.findWithDefault quiet ident m
          update = if received then Activity tx (S.insert port rx) else Activity (S.insert port tx) rx
       in (M.insert ident update m, ())

outgoing :: Context -> Word64 -> IP -> IP -> ByteString -> IO ()
outgoing ctx arrived source dest payload = do
  T.dispatched ctx.metrics arrived
  Table active _ <- readIORef ctx.current
  case (M.lookup dest active, portsOf payload) of
    (Just (Binding r via label), Just (src, dst))
      | source == alias ctx.self dest && src /= 0 && dst /= 0,
        allows r.ports dst || allows r.listeners src -> do
          unless (allows r.listeners src) (bootTime >>= remember ctx (r.identity, src, dst))
          sent <- sendFrom ctx.transport r.source via payload
          if sent
            then do
              record ctx r.identity (if allows r.ports dst then dst else src) False
              T.traffic ctx.metrics T.Transmit label 1 (B.length payload)
            else T.dropped ctx.metrics T.SendFailed 1
    (Nothing, _) -> T.dropped ctx.metrics T.NoPath 1
    _ -> T.dropped ctx.metrics T.Forbidden 1

input :: Forwarder -> Origin -> Maybe IP -> ByteString -> IO ()
input (Forwarder ctx tunnel probes _) origin localIP payload
  | control payload && B.length payload <= 1400 = do
      now <- bootTime
      accepted <- atomically $ do
        full <- isFullTBQueue probes
        unless full (writeTBQueue probes (now, origin, localIP, payload))
        pure (not full)
      if accepted then T.enqueued ctx.metrics else T.dropped ctx.metrics T.QueueFull 1
  | Broker _ <- origin = pure ()
  | otherwise = do
      Table _ active <- readIORef ctx.current
      case (M.lookup origin active, portsOf payload) of
        (Just (Binding r _ label), Just (src, dst)) | src /= 0 && dst /= 0 -> do
          let local = allows r.listeners dst
          established <-
            if local
              then pure False
              else do
                now <- bootTime
                (> now) . M.findWithDefault 0 (r.identity, dst, src) <$> readIORef ctx.replies
          if Policy.deliver local (allows r.ports src) established
            then do
              record ctx r.identity (if allows r.ports src then src else dst) True
              T.traffic ctx.metrics T.Receive label 1 (B.length payload)
              D.inject tunnel (selected r) (alias ctx.self (selected r)) payload
            else T.dropped ctx.metrics T.Forbidden 1
        _ -> T.dropped ctx.metrics T.Forbidden 1

measure :: Forwarder -> Double -> IO D.Stats
measure (Forwarder ctx tunnel _ samples) now = do
  current <- D.stats tunnel
  T.backlog ctx.metrics current.queued current.oldestSeconds
  old <- atomicModifyIORef' samples (\s -> (current, s))
  let count key kind = when (key current > key old) $ T.dropped ctx.metrics kind (fromIntegral (key current - key old))
  count (.dropped) T.QueueFull
  count (.undelivered) T.SendFailed
  count (.rejected) T.Oversized
  atomicModifyIORef' ctx.replies (\m -> (M.filter (> now) m, ()))
  pure current
