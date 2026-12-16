{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Paths
  ( Peers,
    Peer (..),
    Observation (..),
    Proof (..),
    restore,
    records,
    route,
    update,
    confirm,
    claims,
    candidates,
    activity,
    preference,
    named,
    localPair,
    ready,
    requested,
    settled,
    moved,
    reallocated,
    diagnostics,
  )
where

import Control.Applicative ((<|>))
import Control.Monad (guard)
import Data.Aeson
import Data.ByteString qualified as B
import Data.Containers.ListUtils (nubOrd)
import Data.IP
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Word (Word16)
import GHC.Generics (Generic)
import IDR.Connectivity.Diagnostics qualified as D
import IDR.Connectivity.Local
import IDR.Connectivity.Server (RelayInfo (..))
import IDR.Connectivity.Types
import MAlonzo.Code.Choice qualified as Policy

data Observation = Observation
  { received :: Double,
    confirmations :: Int,
    since :: Double,
    source :: Maybe IP
  }
  deriving (Eq)

data Hold = UntilChange | RetryAt Double | Trial Double Double (S.Set Word16) deriving (Eq)

held :: Double -> Hold -> Bool
held _ UntilChange = True
held now (RetryAt deadline) = now < deadline
held now (Trial _ deadline _) = now < deadline

data Strike = Strike
  { count :: Int,
    expires :: Double,
    answered :: S.Set Word16
  }
  deriving (Eq)

data Peer = Peer
  { advert :: Advert,
    addresses :: Pair,
    groups :: Map Text Double,
    observations :: Map Path Observation,
    current :: Maybe Path,
    started :: Double,
    lastHeard :: Double,
    lastExchange :: Maybe Double,
    lost :: Maybe Double,
    attempted :: Maybe (Double, S.Set Word16),
    quarantine :: Map Path Hold,
    remoteHold :: Map Path Double,
    strikes :: Map Path Strike,
    next :: Double,
    nextSearch :: Double
  }
  deriving (Eq)

type Peers = Map Identity Peer

-- Remember a machine's alias and last verified direct path across a local
-- restart, but only within this boot. A relay allocation cannot be restored.
data Record = Record Advert String [(Text, Double)] (Maybe Contact) Double deriving (Generic)

instance FromJSON Record

instance ToJSON Record

records :: Peers -> [Record]
records peers =
  [ Record
      p.advert
      (show p.addresses.ipv4)
      (M.toList p.groups)
      (case p.current of Just (Direct c) -> Just c; _ -> Nothing)
      p.lastHeard
  | p <- M.elems peers
  ]

localPair :: Config -> Identity -> Pair
localPair cfg identity = Pair (read (cfg.ipv4Prefix ++ ".0.1")) (alias6 cfg identity)

empty :: Double -> Pair -> Advert -> Peer
empty now pair ad = Peer ad pair M.empty M.empty Nothing now now Nothing (Just now) Nothing M.empty M.empty M.empty now now

restore :: Config -> Identity -> LocalNetwork -> Double -> [Record] -> (Peers, Map IP Identity, Maybe IP)
restore cfg self net now savedPeers =
  ( batch.peers,
    M.fromList [(old, p.advert.identity) | (old, p) <- restored, old /= p.addresses.ipv4, M.member p.advert.identity batch.peers],
    batch.conflict
  )
  where
    restored = mapMaybe recover savedPeers
    batch = foldl' (\acc (_, peer) -> reserve acc peer) (start cfg self M.empty) restored
    recover (Record ad v4 names saved lastHeard) = do
      IPv4 num <- ipAddress v4
      IPv4 base <- pure (localPair cfg self).ipv4
      -- A prefix change moves every alias together. Retain the peer's
      -- verified path so packets in flight still reach the same listener.
      let ip = IPv4 (toIPv4 (take 2 (fromIPv4 base) ++ drop 2 (fromIPv4 num)))
      guard (ip /= IPv4 base && ad.identity /= self)
      let fresh = empty now (Pair ip (alias6 cfg ad.identity)) ad
          old = Direct <$> (saved >>= \c -> c <$ guard (addressOK net c.address))
      pure
        ( IPv4 num,
          fresh
            { current = old,
              lastHeard = lastHeard,
              groups = M.intersection (now <$ M.fromList names) (M.map (const ()) cfg.peers <> M.map (const ()) cfg.publish),
              observations = M.fromList [(path, Observation lastHeard 2 lastHeard Nothing) | Just path <- [old]]
            }
        )

-- The first two addresses of the /16 are reserved. Repeated installations
-- behind the same NAT cannot take one another's addresses.
allocate :: Config -> Identity -> S.Set IP -> Maybe IP
allocate cfg (Identity bytes) used =
  let seed = B.foldl' (\a b -> a * 256 + fromIntegral b) (0 :: Int) (B.take 3 bytes)
      at n = read (cfg.ipv4Prefix ++ "." ++ show (n `div` 256) ++ "." ++ show (n `mod` 256))
   in listToMaybe [ip | offset <- [0 .. 65532], let ip = at (2 + (seed + offset) `mod` 65533), S.notMember ip used]

-- The local address is occupied too. Keep the first owner of an alias:
-- other machines derive it independently, so picking a different free
-- address on this machine would disagree with them.
data Batch = Batch {used :: S.Set IP, peers :: Peers, conflict :: Maybe IP}

start :: Config -> Identity -> Peers -> Batch
start cfg self peers = Batch (S.insert (alias6 cfg self) used) peers Nothing
  where
    used = S.fromList (concat [[p.addresses.ipv4, p.addresses.ipv6] | p <- M.elems peers])

reserve :: Batch -> Peer -> Batch
reserve batch p
  | M.member p.advert.identity batch.peers = batch
  | S.member v6 batch.used = batch {conflict = Just v6}
  | S.member v4 batch.used = batch {conflict = Just v4}
  | otherwise = Batch (S.insert v4 (S.insert v6 batch.used)) (M.insert p.advert.identity p batch.peers) batch.conflict
  where
    Pair v4 v6 = p.addresses

add :: Config -> Identity -> Double -> [Advert] -> Peers -> (Peers, Maybe IP)
add cfg self now offers previous
  | null new = (previous, Nothing)
  | otherwise = (batch.peers, batch.conflict)
  where
    new = [a | a <- offers, M.notMember a.identity previous]
    batch = foldl' register (start cfg self previous) new
    register prior ad
      | M.size prior.peers >= cfg.maxPeers = prior
      | Just v4 <- allocate cfg ad.identity prior.used =
          reserve prior (empty now (Pair v4 (alias6 cfg ad.identity)) ad)
      | otherwise = prior

claims :: Config -> Identity -> Inventory -> Double -> Peers -> (Peers, Maybe IP)
claims cfg self inv now ps = add cfg self now offers (M.mapMaybe retain ps)
  where
    offers = [s.transport | s : _ <- M.elems inv.services]
    retain p =
      let active = M.filter (\seen -> now - seen < 180) p.groups
          workload = M.member p.advert.identity inv.services
       in if M.null active && not workload then Nothing else Just p {groups = active}

data Proof = Proof Advert (Maybe Text) (Maybe Path) Bool (Maybe Bool) (Maybe IP)

-- Build the index of occupied aliases only once when many machines
-- introduce themselves after the same outage.
confirm :: Config -> Identity -> Double -> [Proof] -> Peers -> (Peers, Maybe IP)
confirm cfg self now proofs ps = (foldl' (learnProof now) admitted proofs, conflict)
  where
    (admitted, conflict) = add cfg self now [ad | Proof ad _ _ _ _ _ <- proofs] ps

-- Refreshing a NAT binding can change its address. A proof for a new
-- binding cannot be used as the second observation of an old one.
learnProof :: Double -> Peers -> Proof -> Peers
learnProof now ps (Proof offer group path requireShared remoteBlocked local) =
  M.adjust learn offer.identity ps
  where
    learn before =
      let -- The confirmation echoes our challenge and carries no hint
          -- of its own. Keep the hint only for the same offer.
          ad = if offer == before.advert {relayId = Nothing} then before.advert else offer
          direct ad' = filter ((== Local) . (.kind)) ad'.candidates
          prior
            | now - before.lastHeard > 45 || (ad /= before.advert && direct ad /= direct before.advert) =
                before {quarantine = M.filter (\case RetryAt {} -> True; _ -> False) before.quarantine}
            | otherwise = before
          p = case (prior.current, path) of
            -- Both ends must know when only the shared UDP
            -- socket can carry traffic to this address.
            (Just (Direct old), Just (Punched c))
              | requireShared,
                c.address == old.address,
                M.notMember (Direct old) prior.quarantine ->
                  suppress now (Direct old) prior
            _ -> prior
       in p
            { advert = ad,
              lastHeard = now,
              lastExchange = if isJust path then p.lastExchange else Just now,
              -- A firewall may drop only service data. Both sides must try a
              -- relay, even the side which receives no indication of the loss.
              -- Never echo a peer's report as our own or a hold can renew itself.
              remoteHold = case (path, remoteBlocked) of
                (Just key, Just True) -> M.insert key (now + 45) p.remoteHold
                (Just key, Just False) -> M.delete key p.remoteHold
                _ -> p.remoteHold,
              groups = maybe p.groups (\k -> M.insert k now p.groups) group,
              observations = case path of
                Nothing -> retained ad p
                Just key -> M.alter (Just . observe) key (retained ad p),
              next = if p.advert /= ad then now else p.next,
              nextSearch = if p.advert /= ad then now else p.nextSearch
            }
    -- Even a fresh round trip via the broker can retire an outdated
    -- observation. Forward on the old path until a replacement works.
    retained ad p = M.filterWithKey (\k _ -> not (superseded k) && (p.advert == ad || not (listed k p.advert) || listed k ad)) p.observations
    -- With endpoint-dependent NAT the actual source may have never
    -- appeared in either advertisement. A newly proven binding to this
    -- same machine replaces that implicit mapping immediately.
    superseded old@(Punched c)
      | Just (Punched replacement) <- path =
          c /= replacement && isV6 c.address == isV6 replacement.address && not (listed old offer)
    superseded old@(Direct c)
      | Just (Direct replacement) <- path =
          c /= replacement && isV6 c.address == isV6 replacement.address && not (listed old offer)
    superseded _ = False
    listed (Direct c) advert = Candidate Local c `elem` advert.candidates
    listed (Punched c) advert = any ((== c) . (.destination)) advert.candidates
    listed (Relay _ c) advert = Candidate Relayed c `elem` advert.candidates
    observe (Just old)
      | now - old.received < 0.25 = old
      | now - old.received < 60 = old {received = now, confirmations = min 2 (old.confirmations + 1), source = local}
    observe _ = Observation now 1 now local

named :: Peers -> Map Text Peer
named = M.fromListWith newer . concatMap entries . M.elems
  where
    entries p = [(g, p) | g <- M.keys p.groups]
    newer a b = if a.lastHeard >= b.lastHeard then a else b

candidates :: Inventory -> Peer -> [Candidate]
candidates inv p =
  nubOrd
    ( concatMap (\label -> M.findWithDefault [] label inv.hosts) (M.keys p.groups)
        ++ concat [s.transport.candidates | s : _ <- [M.findWithDefault [] p.advert.identity inv.services]]
        ++ p.advert.candidates
    )

preference :: LocalNetwork -> Path -> (Int, Bool, Int)
preference net path = case path of
  Direct c -> (if onLink net c.address then 0 else 1, not (isV6 c.address), 0)
  Punched c -> (1, not (isV6 c.address), 1)
  Relay {} -> (2, False, 0)

-- A service port can be blocked even though a fresh signed exchange
-- confirmed which machine owns the shared endpoint.
confirmed :: Double -> Maybe RelayInfo -> Peer -> Path -> Bool
confirmed now relay p via = case M.lookup via p.observations of
  Nothing -> False
  Just sample -> now - sample.received < timeout sample
  where
    timeout sample = case via of
      Direct _ -> if settled sample then 45 else 20
      Punched _ -> 23
      Relay lease _ -> if Just lease == fmap (.lease) relay then 23 else 0

usablePath :: Double -> Maybe RelayInfo -> Peer -> Path -> Bool
usablePath now relay p via =
  confirmed now relay p via
    && not (any (held now) (M.lookup via p.quarantine))
    && M.findWithDefault 0 via p.remoteHold <= now

ready :: Double -> Maybe RelayInfo -> Peer -> Bool
ready now relay p = maybe False (usablePath now relay p) p.current

settled :: Observation -> Bool
settled sample = sample.received - sample.since >= 12

requested :: Inventory -> Peer -> Bool
requested inv p = not (M.null p.groups) || any (.present) (M.findWithDefault [] p.advert.identity inv.services)

-- With the same addresses a live path can carry on while we check
-- again. Clearing a hold must never promote an old alternative.
moved :: Double -> Maybe RelayInfo -> LocalNetwork -> LocalNetwork -> Peer -> Peer
moved now relay old net p =
  let sameAddresses = old.assigned == net.assigned
      keep = case p.current of
        Just path | sameAddresses && ready now relay p -> M.restrictKeys p.observations (S.singleton path)
        _ -> M.empty
      fresh = p {observations = keep, attempted = Nothing, next = now}
   in if sameAddresses && old.gateways == net.gateways
        then fresh
        else fresh {quarantine = M.empty, remoteHold = M.empty, strikes = M.empty}

diagnostics :: Double -> Maybe RelayInfo -> Text -> Peer -> [D.Entry]
diagnostics now relay name p = trouble ++ local ++ remote
  where
    label = "Peer " <> name
    via (Direct c) = "direct " <> D.family (isV6 c.address)
    via (Punched c) = "punched " <> D.family (isV6 c.address)
    via Relay {} = "relay"
    trouble
      | Just (since, _) <- p.attempted = [D.Entry label "service traffic unanswered, checking the path" (Just since) (Just p.next)]
      | ready now relay p = []
      | otherwise = [D.Entry label (maybe "no verified path" (\path -> via path <> " awaiting confirmation") p.current) p.lost (Just p.next)]
    local = [D.Entry label (via path <> " " <> message) Nothing retry | (path, hold) <- M.toList p.quarantine, let (message, retry) = explain hold]
    remote = [D.Entry label (via path <> " held by peer") Nothing (Just until') | (path, until') <- M.toList p.remoteHold]
    explain UntilChange = ("held until network change after repeated data loss", Nothing)
    explain (RetryAt at) = ("held after unanswered traffic", Just at)
    explain (Trial _ at _) = ("testing shared UDP after unanswered traffic", Just at)

-- Proofs and traffic failures for a previous lease say nothing about
-- the channels of a replacement lease, even at the same remote address.
reallocated :: Double -> Peer -> Peer
reallocated now p = case p.current of
  Just Relay {} -> p {observations = clear p.observations, quarantine = clear p.quarantine, remoteHold = clear p.remoteHold, attempted = Nothing, next = now}
  _ -> p
  where
    clear :: Map Path a -> Map Path a
    clear = M.filterWithKey (\k _ -> case k of Relay {} -> False; _ -> True)

-- Do not keep moving back to an address at which only the control
-- listener works. Forget this history when the uplink changes.
suppress :: Double -> Path -> Peer -> Peer
suppress now path p =
  let previous = M.findWithDefault (Strike 0 now S.empty) path p.strikes
      delay = min 1800 (90 * 2 ^ previous.count)
   in p
        { quarantine = M.insert path (RetryAt (now + delay)) p.quarantine,
          strikes = M.insert path (Strike (min 5 (previous.count + 1)) (now + 3600) previous.answered) p.strikes,
          attempted = Nothing,
          next = now,
          nextSearch = now
        }

-- A sleeping machine answers neither checks nor traffic. Require the
-- check on this very path to have succeeded during the failed transfer
-- before attributing a loss to the service port.
activity :: LocalNetwork -> Double -> Maybe RelayInfo -> Activity -> Peer -> Peer
activity net now relay (Activity pending rx) prior
  | S.null pending || not (ready now relay p) = p {attempted = Nothing}
  | Just old <- p.current,
    now - first >= threshold,
    Just proof <- M.lookup old p.observations,
    proof.received >= first,
    now - proof.received < 6 =
      let failed = suppress now old p
          tryShared (RetryAt deadline) = Trial (now + 15) deadline waiting
          tryShared other = other
       in case old of
            Direct c
              | not (onLink net c.address) ->
                  failed {quarantine = M.adjust tryShared old failed.quarantine}
            _ -> failed
  | otherwise = p {attempted = Just (first, waiting), next = now}
  where
    -- The same port must have remained unanswered. A healthy sibling
    -- warrants a longer wait for a stopped workload, but cannot rule out
    -- a router which only forwards some of the service ports.
    threshold = case prior.current of
      Just direct@Direct {} | repeated direct waiting -> 5
      _ | not (S.null rx) -> 60
      _ -> 10
    repeated key ports = any (not . S.disjoint ports . (.answered)) (M.lookup key prior.strikes)
    (first, waiting) = case prior.attempted of
      Just (since, ports) | not (S.disjoint ports pending) -> (since, S.intersection ports pending)
      _ -> (now, pending)
    -- The service can come back just as we switch paths. Give native
    -- traffic one more chance. Only keep using shared UDP if the same
    -- port answers promptly there after both failures.
    p = case prior.current of
      Just (Punched c)
        | let key = Direct c,
          Just (Trial deadline retryAt ports) <- M.lookup key prior.quarantine,
          now <= deadline,
          let replies = S.intersection ports rx,
          not (S.null replies) ->
            let hold = if repeated key replies then UntilChange else RetryAt retryAt
                remember strike = strike {answered = replies}
             in prior
                  { quarantine = M.insert key hold prior.quarantine,
                    strikes = M.adjust remember key prior.strikes
                  }
      _ -> prior

update :: LocalNetwork -> Double -> Maybe RelayInfo -> Peer -> Peer
update net now relay p =
  let available ip = any (\(local, _) -> isV6 local == isV6 ip) net.assigned
      valid path =
        usablePath now relay p path && case path of
          Direct c -> available c.address
          Punched c -> available c.address
          Relay {} -> True
      rank = preference net
      best = listToMaybe (sortOn rank (filter valid (M.keys p.observations)))
      selectedPath = case (p.current, best) of
        -- A restarted recipient must be able to answer on the only
        -- verified path while the initiator asks for a relay.
        (Nothing, _) ->
          best
            <|> listToMaybe
              [ k
              | (k, o) <- M.toList p.observations,
                M.member k p.remoteHold,
                now - o.received < 5
              ]
        (Just active, Just better)
          | let observed = p.observations M.! better,
            Policy.switch (not (valid active)) (rank better < rank active) (toInteger observed.confirmations) ->
              best
        -- Missing probes alone cannot revoke a peer. Keep the forwarding
        -- path for traffic and reconnect in the background.
        _ -> p.current
      changed = p.current /= selectedPath
      -- A later service restart is independent of this retry. Start
      -- the short window when native traffic actually resumes, even
      -- when the other end held the fallback through a long sleep.
      retain key strike
        | changed, Just key == selectedPath, Direct {} <- key = Just strike {expires = now + 30}
        -- With a healthy sibling the pending trial can last a full minute.
        | Just key == selectedPath, isJust p.attempted = Just strike
        | now < strike.expires || M.lookup key p.quarantine == Just UntilChange = Just strike
        | Just (Punched c) <- p.current, key == Direct c, not (S.null strike.answered) = Just strike
        | otherwise = Nothing
      retry = case best of
        Just better
          | Just active <- p.current,
            rank better < rank active,
            Just o <- M.lookup better p.observations,
            now - o.received < 1 ->
              min p.next (o.received + 0.35)
        _ -> p.next
   in p
        { current = selectedPath,
          lost = if maybe False valid selectedPath then Nothing else p.lost <|> Just now,
          attempted = if changed then Nothing else p.attempted,
          next = if changed then now else retry,
          quarantine = M.filter (held now) p.quarantine,
          remoteHold = M.filter (> now) p.remoteHold,
          strikes = M.mapMaybeWithKey retain p.strikes,
          observations = M.filterWithKey (\k o -> Just k == selectedPath || now - o.received < 60) p.observations
        }

route :: Config -> Inventory -> Maybe RelayInfo -> Double -> Peer -> Maybe Route
route cfg inv relay now p = do
  path <- p.current
  (destination, overhead) <- case path of
    Direct c -> Just (c, 0)
    Punched c -> Just (c, 4)
    Relay lease _ -> do
      r <- relay
      guard (lease == r.lease)
      pure (r.transport, r.overhead)
  let mesh = M.findWithDefault [] p.advert.identity inv.services
      clients = M.intersection cfg.peers p.groups
      serving = M.intersection cfg.publish p.groups
      singles = map (\v -> Ports v v) . S.toAscList . S.fromList
      outgoingSetup = concatMap (.setupPorts) (M.elems clients)
      incomingSetup = concatMap (.setupPorts) (M.elems serving)
      ports = singles (concatMap (.ports) mesh ++ concatMap (.ports) (M.elems clients) ++ outgoingSetup)
      listeners = singles (map (.localPort) mesh ++ concatMap (.ports) (M.elems serving) ++ incomingSetup)
      -- The peer can use DTLS over a smaller uplink even when this
      -- machine reaches the same relay over a stream.
      base = if isV6 destination.address then 80 else 60
      limit = case path of
        Relay {} -> minimum (1500 : [base + overhead + budget | Just budget <- [p.advert.relayBudget, relay >>= (.budget)]])
        _ -> 1500
      -- Source selection at the peer can differ from our destination
      -- selection, for example with global and private IPv6 addresses.
      -- Only a proven address of this same family can originate traffic.
      verified
        | isJust p.lost = S.empty
        | otherwise = case path of
            Direct c ->
              S.insert c.address $
                S.fromList
                  [ a.address
                  | key@(Direct a) <- M.keys p.observations,
                    isV6 c.address == isV6 a.address,
                    M.notMember key p.quarantine,
                    M.notMember key p.remoteHold
                  ]
            Punched c -> S.singleton c.address
            Relay {} -> S.empty
      source = M.lookup path p.observations >>= (.source)
  pure (Route p.advert.identity p.addresses path (confirmed now relay p path) source verified destination overhead limit (S.fromList (outgoingSetup ++ incomingSetup)) ports listeners)
