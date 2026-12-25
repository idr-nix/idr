-- The side that trusts endpoints: ask for their IDs, challenge every address
-- offered for one, and publish an address only while its proof is fresh.
module IDR.LAN.Lookup (Label, Peers, Published, Finder, newFinder, receiveOffers, find) where

import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.STM
import Control.Monad (forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.IP (IP)
import Data.List (elemIndex)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import IDR.LAN.Identity (Public (..), Verdict (..), checkAnswer, encodeChallenge, newNonce)
import IDR.LAN.Interfaces (Interface (..), onLink)
import IDR.LAN.Metrics (Counters, bootMillis, count, timed)
import IDR.LAN.Multicast (Link (..), Links, Offer (..), enquiry, multicast, offers)
import IDR.LAN.Socket (receiveAnswer, withChallenger)
import MAlonzo.Code.Lease (confirm, current, hurry)
import Network.Socket (PortNumber, SockAddr)
import Network.Socket.ByteString (send)
import System.Timeout (timeout)

type Label = String

-- The current identity first, then a retained one.
type Peers = Map Label [Public]

type Published = Map Label [IP]

data Target = Target
  { label :: Label,
    public :: Public,
    address :: IP,
    port :: PortNumber,
    index :: Int
  }
  deriving (Eq, Ord)

data Live = Live
  { target :: Target,
    deadline :: Integer,
    recheck :: Integer
  }

-- When the last challenge to a target was sent, and whether the target proved
-- itself.
data Event = Offered Int [Offer] | Finished Target Integer Bool

data Finder = Finder
  { peers :: Peers,
    links :: TVar Links,
    events :: TBQueue Event,
    counters :: Counters
  }

data State = State
  { known :: Links,
    live :: Map (Label, IP) Live,
    busy :: Set.Set Target,
    -- Targets that were just challenged, until they may be again.
    resting :: Map Target Integer,
    askAt :: Integer,
    gap :: Integer
  }

-- Milliseconds. An address that stops answering has about ten more attempts
-- before its lease ends.
lease, interval, grace, attempt :: Integer
lease = 25000
interval = 15000
grace = 4000
attempt = 1000

-- Challenges to offered addresses at a time, for one peer and for all.
perPeer, inTotal :: Int
perPeer = 8
inTotal = 32

newFinder :: Peers -> TVar Links -> Counters -> IO Finder
newFinder peers links counters = (\events -> Finder {peers, links, events, counters}) <$> newTBQueueIO 256

receiveOffers :: Finder -> Int -> SockAddr -> ByteString -> IO ()
receiveOffers f index from bytes = unless (null offered) $ do
  accepted <- atomically $ (True <$ writeTBQueue f.events (Offered index offered)) `orElse` pure False
  unless accepted (count f.counters "offers_dropped_total")
  where
    offered = offers [public.ident | public <- Set.toList (Set.fromList (concat (Map.elems f.peers)))] from bytes

-- Calls publish with each change of the addresses. Those that a previous run
-- proved just before it ended stay until this one has had time to ask again.
find :: Finder -> Published -> (Published -> IO ()) -> IO ()
find f inherited publish = do
  began <- bootMillis
  step (began + grace) Nothing (State Map.empty Map.empty Set.empty Map.empty 0 attempt)
  where
    step handover published before = do
      now <- bootMillis
      links <- readTVarIO f.links
      let followed = relink now links before
          entries = Map.elems followed.live
          fresh = current () now (.deadline) entries
          expired = length fresh /= length entries
          state =
            (if expired then askSoon now else id)
              followed
                { live = Map.fromList [((l.target.label, l.target.address), l) | l <- fresh],
                  resting = Map.filter (> now) followed.resting
                }
          due = [l.target | l <- Map.elems state.live, l.recheck <= now, Set.notMember l.target state.busy]
          asking = state.askAt <= now
          held = if now < handover then Map.intersection inherited f.peers else Map.empty
          found = Map.fromListWith Set.union [(label, Set.singleton ip) | (label, ip) <- Map.keys state.live]
          addresses = Map.map Set.toAscList (Map.unionsWith Set.union [Map.map (const Set.empty) f.peers, Map.map Set.fromList held, found])
      when (published /= Just addresses) (publish addresses)
      forM_ due (challenge f links 1)
      when asking $ do
        count f.counters "queries_total"
        let idents = [public.ident | public <- Set.toList (Set.fromList (concat (Map.elems f.peers)))]
        forM_ (chunks 16 idents) $ \some ->
          void (Map.traverseWithKey (\index link -> multicast index link (enquiry some)) links)
      let started =
            state
              { busy = Set.union state.busy (Set.fromList due),
                askAt = if asking then now + state.gap else state.askAt,
                gap = if asking then min 60000 (state.gap * 2) else state.gap
              }
          -- The wait does not count the time that the machine sleeps, so look
          -- at the clock again soon while an address could expire.
          waits =
            [started.askAt]
              ++ [handover | now < handover]
              ++ [now + 5000 | not (Map.null started.live)]
              ++ [l.deadline | l <- Map.elems started.live]
              ++ [l.recheck | l <- Map.elems started.live, Set.notMember l.target started.busy]
      timer <- registerDelay (fromInteger (max 1 (minimum waits - now) * 1000))
      event <-
        atomically $
          (Just <$> readTBQueue f.events)
            `orElse` (Nothing <$ (readTVar f.links >>= check . (/= links)))
            `orElse` (Nothing <$ (readTVar timer >>= check))
      after <- case event of
        Nothing -> pure started
        Just (Finished t sent proven) -> finish f t sent proven started
        Just (Offered index offered) -> consider f index offered started
      step handover (Just addresses) after

askSoon :: Integer -> State -> State
askSoon now state = state {askAt = now, gap = attempt}

-- An address goes as soon as its uplink no longer reaches it directly. Any
-- other change of the uplink makes it prove itself again.
relink :: Integer -> Links -> State -> State
relink now links state
  | links == state.known = state
  | otherwise = askSoon now state {known = links, live = Map.mapMaybe keep state.live}
  where
    keep l = do
      link <- Map.lookup l.target.index links
      if
        | not (onLink link.interface l.target.address) -> Nothing
        | Map.lookup l.target.index state.known == Just link -> Just l
        | otherwise -> Just l {deadline = hurry now grace l.deadline, recheck = now}

consider :: Finder -> Int -> [Offer] -> State -> IO State
consider f index offered state = go state candidates
  where
    candidates =
      [ Target {label, public, address = offer.ip, port = offer.port, index}
      | offer <- offered,
        Just link <- [Map.lookup index state.known],
        onLink link.interface offer.ip,
        (label, publics) <- Map.toList f.peers,
        public <- publics,
        public.ident == offer.ident
      ]
    go s [] = pure s
    go s (t : rest)
      | Set.member t s.busy || Map.member t s.resting = go s rest
      | Set.size s.busy >= inTotal + Map.size s.live || length [() | b <- Set.toList s.busy, b.label == t.label] >= perPeer = do
          count f.counters "offers_dropped_total"
          go s rest
      | otherwise = do
          challenge f s.known 3 t
          go s {busy = Set.insert t s.busy} rest

finish :: Finder -> Target -> Integer -> Bool -> State -> IO State
finish f t sent proven state = do
  now <- bootMillis
  let place = (t.label, t.address)
      previous = Map.lookup place state.live
      reachable = maybe False (\link -> onLink link.interface t.address) (Map.lookup t.index state.known)
      rest = Map.insert t (now + if proven then attempt else 10000) state.resting
      done = state {busy = Set.delete t state.busy, resting = rest}
      rank target = fromMaybe maxBound (elemIndex target.public (Map.findWithDefault [] target.label f.peers))
      -- Follow the current identity once it answers: the retained one is
      -- about to go.
      followed = case previous of
        Just l | rank l.target < rank t -> l.target
        _ -> t
  pure $
    if
      | proven && reachable ->
          let entry = Live {target = followed, deadline = confirm lease sent, recheck = sent + interval}
           in done {live = Map.insert place entry done.live}
      | Just l <- previous,
        l.target == t ->
          done {live = Map.insert place l {recheck = max now (sent + attempt)} done.live}
      | otherwise -> done

challenge :: Finder -> Links -> Int -> Target -> IO ()
challenge f links attempts t = void $ forkFinally (timed f.counters "challenge_seconds_total" (repeatedly attempts)) $ \result -> do
  now <- bootMillis
  let (sent, proven) = either (const (now, False)) id result
  count f.counters ("challenges_total{result=\"" ++ (if proven then "proven" else "silent") ++ "\"}")
  atomically (writeTBQueue f.events (Finished t sent proven))
  where
    repeatedly left = do
      (sent, proven) <- once
      if proven || left <= 1
        then pure (sent, proven)
        else do
          now <- bootMillis
          threadDelay (fromInteger (max 0 (sent + attempt - now) * 1000))
          repeatedly (left - 1)
    once = do
      nonce <- newNonce
      sent <- bootMillis
      answered <- case Map.lookup t.index links of
        Nothing -> pure Nothing
        Just link ->
          timeout (fromInteger attempt * 1000) . withChallenger link.interface.name t.address t.port $ \s -> do
            void (send s (encodeChallenge t.public nonce))
            listen s nonce (4 :: Int)
      pure (sent, answered == Just True)
    -- Verification costs more than sending something to verify.
    listen _ _ 0 = pure False
    listen s nonce n = do
      answer <- receiveAnswer s
      case maybe Unrelated (checkAnswer t.public nonce t.address) answer of
        Proven -> pure True
        Forged -> count f.counters "signatures_rejected_total" >> listen s nonce (n - 1)
        Unrelated -> listen s nonce (n - 1)

chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = let (some, rest) = splitAt n xs in some : chunks n rest
