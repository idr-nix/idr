{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Probe (Round (..), Sources, sourcesOf, checkAll, consume) where

import Control.Monad (foldM, forM_, guard, unless, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Containers.ListUtils (nubOrd)
import Data.IP (IP)
import Data.List (sortOn)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as Text
import IDR.Connectivity.Check qualified as Ck
import IDR.Connectivity.Forward qualified as F
import IDR.Connectivity.Local
import IDR.Connectivity.Paths qualified as P
import IDR.Connectivity.Server qualified as Server
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import System.Random (randomRIO)

data Round = Round
  { cfg :: Config,
    keys :: Ck.Credentials,
    net :: LocalNetwork,
    inventory :: Inventory,
    local :: Advert,
    socket :: Server.Transport,
    connected :: Bool,
    metrics :: T.Telemetry,
    relay :: Maybe Server.RelayInfo,
    channels :: S.Set Contact,
    now :: Double,
    uplink :: Maybe (Double, T.Trigger),
    sources :: Sources,
    retired :: S.Set IP
  }

-- A caller behind NAT can initiate native WireGuard to a public listener.
-- The listener can identify one such caller by address. Once two callers
-- share a NAT, both need their verified control ports for disambiguation.
type Sources = M.Map IP (Maybe Identity)

sourcesOf :: M.Map Identity Route -> Sources
sourcesOf routes =
  M.fromListWith
    (\_ _ -> Nothing)
    [(ip, Just r.identity) | r <- M.elems routes, ip <- S.toList r.verified]

ambiguous :: Round -> Maybe Identity -> Contact -> Bool
ambiguous r peer c = case M.lookup c.address r.sources of
  Nothing -> False
  Just Nothing -> True
  Just (Just owner) -> maybe False (/= owner) peer

data RequestPath = Native | Shared | SharedOnly deriving (Eq)

-- A TURN address identifies the peer within one allocation. A NATS
-- subject is a return mailbox only and can never become a data path.
via :: Server.Origin -> Bool -> Maybe Path
via (Server.UDP c) shared = Just (if shared then Punched c else Direct c)
via (Server.ViaTurn lease c) _ = Just (Relay lease c)
via Server.Broker {} _ = Nothing

scope :: Maybe Text -> Maybe Identity -> Server.Origin -> Bool -> Bool -> B.ByteString
scope name ident src shared blocked = C.pack (show (name, if isJust name then Nothing else ident, endpoint, shared, blocked))
  where
    endpoint = case src of
      Server.Broker _ -> Nothing
      _ -> Just src

send :: Round -> Maybe IP -> Server.Origin -> Ck.Message -> IO ()
send r local target message = do
  let bytes = Ck.create r.keys message
  ok <- if B.length bytes <= 1400 then Server.sendFrom r.socket local target bytes else pure False
  unless ok (T.dropped r.metrics T.SendFailed 1)

query :: Round -> Maybe Text -> Maybe Identity -> Maybe IP -> Server.Origin -> RequestPath -> Bool -> IO ()
query r name ident local target mode blocked = do
  let shared = mode /= Native
      challenge = Ck.token r.keys r.now ("query" <> scope name ident target shared blocked) Nothing
  send r local target (Ck.Message Ck.Query name ident r.local challenge "" shared (mode == SharedOnly) blocked)
  forM_ (via target shared) $ \path -> T.probed r.metrics (pathMetric r path) T.Sent 1

pathMetric :: Round -> Path -> T.Path
pathMetric r path = F.telemetry r.net path $ case path of
  Direct c -> c.address
  Punched c -> c.address
  Relay _ c -> maybe c.address (.transport.address) r.relay

consume :: Round -> P.Peers -> [(Double, Server.Origin, Maybe IP, B.ByteString)] -> IO (P.Peers, Bool, Maybe IP)
consume r peers packets = do
  (proofs, changed) <- foldM handle ([], False) packets
  let (!confirmed, conflict) = P.confirm r.cfg r.local.identity r.now (reverse proofs) peers
  pure (confirmed, changed, conflict)
  where
    known = Ck.roles r.cfg
    identities = M.keysSet r.inventory.services
    handle state (whenReceived, source, local, packet)
      | r.now - whenReceived >= 5 || any (`S.member` r.retired) local = state <$ T.dropped r.metrics T.Expired 1
      | otherwise = case Ck.decodeCheck packet of
          Just msg | acceptable source, Ck.verify r.keys known identities packet msg -> exchange state source local msg
          _ -> state <$ T.dropped r.metrics T.Forbidden 1
    acceptable (Server.UDP c) = addressOK r.net c.address
    acceptable (Server.ViaTurn lease c) = Just lease == fmap (.lease) r.relay && addressOK r.net c.address
    acceptable (Server.Broker _) = True
    exchange state@(proofs, changed) source local msg = do
      let remote = msg.advert.identity
          context = scope msg.group (Just remote) source msg.shared msg.blocked
          reply = case source of
            Server.Broker _ -> Server.Broker (Ck.subject r.keys (Right remote))
            _ -> source
          sharedOnly =
            msg.requireShared || case (msg.step, source) of
              (Ck.Query, Server.UDP c) ->
                ambiguous r (Just remote) c
                  || maybe False (M.member (Direct c) . (.quarantine)) (M.lookup remote peers)
              _ -> False
          answer step challenge = send r local reply (Ck.Message step msg.group (Just remote) r.local challenge msg.challenge msg.shared sharedOnly msg.blocked)
          receipt = "answer" <> C.pack (show (remote, sharedOnly)) <> context
          localHint = case source of Server.Broker {} -> r.local.relayId; _ -> Nothing
          record = do
            let path = via source (msg.shared || sharedOnly)
            forM_ path $ \p -> T.probed r.metrics (pathMetric r p) T.Answered 1
            let unchanged = case M.lookup remote peers of
                  Just p ->
                    p.current == path
                      && p.advert {relayId = Nothing} == msg.advert
                      && all (`M.member` p.groups) msg.group
                      && P.ready r.now r.relay p
                  Nothing -> False
                hold = if msg.step == Ck.Confirm then Just msg.blocked else Nothing
                advert = case (source, msg.step) of
                  (Server.Broker {}, Ck.Answer) | any ((== Relayed) . (.kind)) msg.advert.candidates -> msg.advert {relayId = Ck.replyRelay msg.challenge}
                  _ -> msg.advert
                !proof = P.Proof advert msg.group path sharedOnly hold local
                !urgent = changed || msg.blocked || not unchanged
            pure (proof : proofs, urgent)
      case msg.step of
        Ck.Query
          | Text.length msg.challenge == 32,
            Text.null msg.response ->
              state <$ answer Ck.Answer (Ck.token r.keys r.now receipt localHint)
        Ck.Answer
          | Text.length msg.challenge == 32,
            Ck.matches r.keys r.now ("query" <> context) Nothing msg.response ->
              answer Ck.Confirm "" >> record
        Ck.Confirm | Text.null msg.challenge, Ck.matches r.keys r.now receipt localHint msg.response -> record
        _ -> state <$ T.dropped r.metrics T.Forbidden 1

-- Healthy peers need only one periodic check. An unanswered check
-- schedules alternatives. A previously better route gets a second
-- observation before it takes over again.
checkAll :: Round -> Bool -> S.Set Identity -> Bool -> [(Text, Advert)] -> P.Peers -> IO P.Peers
checkAll r changed revised solicit hints peers = do
  let named = P.named peers
  forM_ hints $ \(name, ad) -> do
    let held = maybe M.empty (.quarantine) (M.lookup ad.identity peers)
    forM_ (mapMaybe toPath ad.candidates) (probe (Just name) (Just ad.identity) held)
  when (solicit || changed) $ forM_ (M.toList r.inventory.hosts) $ \(name, targets) ->
    when (changed || maybe True (not . P.ready r.now r.relay) (M.lookup name named)) $ do
      let held = maybe M.empty (.quarantine) (M.lookup name named)
      forM_ (mapMaybe toPath targets) (probe (Just name) Nothing held)
      when broker $ query r (Just name) Nothing Nothing (Server.Broker (Ck.subject r.keys (Left name))) Native False
  M.traverseWithKey check peers
  where
    broker = r.connected
    toPath (Candidate Local c) = Just (Direct c)
    toPath (Candidate Mapped c) = Just (Punched c)
    toPath (Candidate Relayed c) = (\a -> Relay a.lease c) <$> r.relay
    probe name ident suppressed path = case path of
      Relay lease target ->
        when (S.member target r.channels && addressOK r.net target.address) (query r name ident Nothing (Server.ViaTurn lease target) Shared (M.member path suppressed))
      Direct target -> udp name ident suppressed target Native
      Punched target -> udp name ident suppressed target Shared
    udp name ident suppressed target preferred = do
      let -- Linux can send during carrier acquisition, before the first
          -- complete address dump. Do not present an empty offer as NAT.
          source = any (\c' -> c'.kind == Local && isV6 c'.destination.address == isV6 target.address) r.local.candidates
          permitted = source && addressOK r.net target.address && target.address `notElem` map fst r.net.assigned
          mode
            | ambiguous r ident target || M.member (Direct target) suppressed = SharedOnly
            | otherwise = preferred
          local = do
            peer <- ident >>= (`M.lookup` peers)
            path <- peer.current
            guard (path == Direct target || path == Punched target)
            proof <- M.lookup path peer.observations
            guard (r.now - proof.received < 45)
            proof.source
      when permitted (query r name ident local (Server.UDP target) mode (mode /= Native && M.member (Punched target) suppressed))
    conflict p = case p.current of
      Just (Direct c) -> P.ready r.now r.relay p && ambiguous r (Just p.advert.identity) c
      _ -> False
    check ident p
      | not changed && S.notMember ident revised && p.next > r.now && not (conflict p) = pure p
      | otherwise = do
          let active = P.ready r.now r.relay p
              force (Punched c) = M.member (Direct c) p.quarantine
              force path = M.member path p.quarantine
              -- Revoking one grant must not strand the other services on
              -- this machine. Use the most recently proven grant for path
              -- checks, renewing the others independently on the same path.
              address = fmap fst (listToMaybe (sortOn (Down . snd) (M.toList p.groups)))
              allTargets = mapMaybe toPath (P.candidates r.inventory p)
              current = case p.current of
                Just (Relay lease _) | Just lease /= fmap (.lease) r.relay -> []
                Just path -> [path]
                Nothing -> []
              better c = case p.current of
                Nothing -> True
                Just a -> P.preference r.net c < P.preference r.net a
              sample = p.current >>= (\key -> M.lookup key p.observations)
              readyForLonger = case p.current of
                Just (Direct c) -> Candidate Local c `elem` p.advert.candidates && maybe False P.settled sample && M.null p.quarantine
                _ -> False
              -- Either end's exchange proves both directions. Stagger the
              -- deadlines so the second machine normally needs no request
              -- of its own. Keep a shared socket's NAT mapping warm.
              earlier = r.local.identity < ident
              interval
                | readyForLonger = if earlier then 27 else 34
                | Just Direct {} <- p.current = if earlier then 6 else 9
                | otherwise = if earlier then 10 else 14
              age = maybe interval (\o -> r.now - o.received) sample
              -- Retry quickly while either end of a moved link may
              -- still be acquiring its route. A reply ends the burst.
              recovering = case r.uplink of
                Just (at, _) -> r.now - at < 5 && maybe True (\o -> o.received < at) sample
                _ -> False
              urgent = changed || recovering || S.member ident revised || not active || null current
              lost = age >= interval + 3
              due = urgent || age >= interval || isJust p.attempted || conflict p
              search = urgent || lost || r.now >= p.nextSearch
              followUp c = case M.lookup c p.observations of
                Just o -> o.confirmations == 1 && r.now - o.received < 3
                _ -> False
              alternatives = [c | c <- allTargets, urgent || lost || (force c && search) || (better c && (search || followUp c))]
              targets = nubOrd ((if due then current else []) ++ alternatives)
          case p.current of
            Just Punched {} | active && (lost || isJust p.attempted) && not (null r.cfg.stun) -> Server.recheckMapping r.socket r.now
            _ -> pure ()
          forM_ (take candidateLimit (sortOn (P.preference r.net) targets)) $ \c ->
            probe address (Just ident) p.quarantine c
          when (broker && (changed || recovering || lost || not active)) $
            query r address (Just ident) Nothing (Server.Broker (Ck.subject r.keys (Right ident))) Native False
          when search $ forM_ (M.toList p.groups) $ \(name, lastSeen) ->
            when (Just name /= address && r.now - lastSeen >= 60) $
              forM_ (take 1 (current ++ targets)) $ \c ->
                probe (Just name) (Just ident) p.quarantine c
          jitter <- randomRIO (0.95, 1.05)
          let delay
                | not active && not (P.requested r.inventory p) = 120
                | recovering = 1
                | Just since <- p.lost = min 15 (1 + (r.now - since) / 6)
                | due = 3
                | otherwise = max 0.35 (interval - age)
          pure
            p
              { P.next = r.now + jitter * delay,
                P.nextSearch = if search then r.now + jitter * 30 else p.nextSearch
              }
