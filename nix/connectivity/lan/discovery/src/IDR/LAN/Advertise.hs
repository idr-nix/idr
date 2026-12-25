-- The machine's own side: announce its discovery IDs and sign challenges.
module IDR.LAN.Advertise (advertise, answerQuery, Advertiser, newAdvertiser) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, forConcurrently_)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket)
import Control.Monad (forM_, forever, unless, void, when)
import Data.ByteString (ByteString)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import IDR.Common.Log (describe, logLine, trySync)
import IDR.LAN.Identity (Identity, Public (..), answerChallenge, decodeChallenge, publicOf)
import IDR.LAN.Interfaces (Family (..), Interface (..), onLink)
import IDR.LAN.Metrics (Counters, bootMillis, count)
import IDR.LAN.Multicast (Link (..), Links, advertisement, asked, multicast)
import IDR.LAN.Socket (Packet (..), openResponder, receiveAt, replyTo)
import Network.Socket (PortNumber, SockAddr, Socket, close)
import System.Directory (doesFileExist)

data Advertiser = Advertiser
  { identities :: [Identity],
    port :: PortNumber,
    links :: TVar Links,
    counters :: Counters,
    -- When each uplink last got an answer.
    answered :: TVar (Map Int Integer),
    -- Signatures left, and when they were last topped up.
    budget :: TVar (Integer, Integer)
  }

newAdvertiser :: [Identity] -> PortNumber -> TVar Links -> Counters -> IO Advertiser
newAdvertiser identities port links counters = do
  now <- bootMillis
  Advertiser identities port links counters <$> newTVarIO Map.empty <*> newTVarIO (signatures, now)

-- Per second, about 3% of one CPU.
signatures :: Integer
signatures = 300

idents :: Advertiser -> [ByteString]
idents a = [(publicOf i).ident | i <- a.identities]

announce :: Advertiser -> Int -> Link -> IO ()
announce a index link = unless (null own) $ do
  count a.counters "answers_total"
  multicast index link (advertisement (idents a) a.port own)
  where
    own = take 8 (Set.toList link.interface.own)

-- An answer goes to everyone on the link and names every ID, so one a second
-- serves all who ask.
answerQuery :: Advertiser -> Int -> SockAddr -> ByteString -> IO ()
answerQuery a index from bytes = when (asked (idents a) from bytes) $ do
  now <- bootMillis
  due <- atomically $ do
    last' <- readTVar a.answered
    let due = maybe True (\t -> now - t >= 1000) (Map.lookup index last')
    due <$ when due (writeTVar a.answered (Map.insert index now last'))
  current <- readTVarIO a.links
  when due (forM_ (Map.lookup index current) (announce a index))

advertise :: Advertiser -> IO ()
advertise a = concurrently_ (follow Map.empty) $ do
  ipv6 <- doesFileExist "/proc/net/if_inet6"
  forConcurrently_ (V4 : [V6 | ipv6]) $ \family ->
    bracket (openResponder a.port family) close (forever . respond a)
  where
    follow previous = do
      current <- atomically $ do
        current <- readTVar a.links
        current <$ check (current /= previous)
      let changed = Map.filterWithKey (\index link -> Map.lookup index previous /= Just link) current
      void (Map.traverseWithKey (announce a) changed)
      -- A second announcement in case the first one is lost.
      threadDelay 1000000
      latest <- readTVarIO a.links
      void (Map.traverseWithKey (announce a) (Map.intersection latest changed))
      follow current

respond :: Advertiser -> Socket -> IO ()
respond a s =
  receiveAt s >>= \received -> forM_ received $ \d -> do
    current <- readTVarIO a.links
    let request = do
          link <- Map.lookup d.interface current
          (ident, nonce) <- decodeChallenge d.payload
          identity <- find (\i -> (publicOf i).ident == ident) a.identities
          if Set.member d.destination link.interface.own && onLink link.interface d.source
            then Just (identity, nonce)
            else Nothing
    forM_ request $ \(identity, nonce) -> do
      allowed <- spend
      if allowed
        then do
          count a.counters "signatures_total"
          sent <- trySync (replyTo s d (answerChallenge identity nonce d.destination))
          either (\problem -> logLine ("Cannot answer " ++ show d.source ++ ": " ++ describe problem)) pure sent
        else count a.counters "signatures_refused_total"
  where
    spend = do
      now <- bootMillis
      atomically $ do
        (left, since) <- readTVar a.budget
        let earned = (now - since) * signatures `div` 1000
            (available, from) = if earned > 0 then (min signatures (left + earned), now) else (left, since)
        writeTVar a.budget (if available > 0 then available - 1 else 0, from)
        pure (available > 0)
