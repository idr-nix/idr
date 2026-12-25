-- Datagrams that wait for the callback. Peers take turns, and so do the port
-- pairs of each peer, by the bytes they send (deficit round robin). A long
-- transfer then delays another flow by at most one turn of each.
module IDR.Connectivity.Datagram.Queue (Queue (..), empty, offer, next, sent, oldest) where

import Data.Bits (shiftL, (.|.))
import Data.ByteString qualified as BS
import Data.IP (IP)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Sequence (Seq (Empty, (:<|)), (|>))
import Data.Sequence qualified as Seq
import Data.Word (Word32, Word64)
import IDR.Connectivity.Datagram.Packet (Datagram (..))
import MAlonzo.Code.IDR.Connectivity.Datagram.Kernel qualified as Kernel

data Waiting = Waiting {datagram :: !Datagram, arrived :: !Word64}

-- Those that wait, in order of their next turn.
data Turns k a = Turns !(Seq k) !(Map k (Share a))

data Share a = Share {credit :: !Int, backlog :: !Int, waiting :: !a}

-- The source address and the two ports.
type Flow = (IP, Word32)

data Queue = Queue
  { peers :: !(Turns IP (Turns Flow (Seq Waiting))),
    count :: !Int,
    used :: !Int,
    dropped :: !Word64,
    -- When the datagram that the callback is sending arrived.
    sending :: !(Maybe Word64)
  }

empty :: Queue
empty = Queue {peers = noTurns, count = 0, used = 0, dropped = 0, sending = Nothing}

capacity, overhead, quantum :: Int
capacity = 4 * 1024 * 1024
-- A small datagram takes more memory than its bytes.
overhead = 256
quantum = 2048

cost :: Datagram -> Int
cost d = BS.length d.contents + overhead

noTurns :: Turns k a
noTurns = Turns Seq.empty M.empty

held :: (Ord k) => k -> Turns k a -> Maybe (Share a)
held k (Turns _ shares) = M.lookup k shares

-- Add to one share, given what waits there.
enter :: (Ord k) => k -> Int -> (Maybe a -> a) -> Turns k a -> Turns k a
enter k size add turns@(Turns order shares) = case held k turns of
  Nothing -> Turns (order |> k) (M.insert k (Share quantum size (add Nothing)) shares)
  Just s -> Turns order (M.insert k s {backlog = s.backlog + size, waiting = add (Just s.waiting)} shares)

leave :: (Ord k) => (a -> Maybe (Waiting, a)) -> Turns k a -> Maybe (Waiting, Turns k a)
leave _ (Turns Empty _) = Nothing
leave inner (Turns order@(k :<| others) shares) = case M.lookup k shares of
  Just s
    | s.credit <= 0 -> leave inner (Turns (others |> k) (M.insert k s {credit = s.credit + quantum} shares))
    | Just (w, rest) <- inner s.waiting ->
        let size = cost w.datagram
            left = s.backlog - size
         in Just . (w,) $
              if left <= 0
                then Turns others (M.delete k shares)
                else Turns order (M.insert k (Share (s.credit - size) left rest) shares)
  _ -> leave inner (Turns others (M.delete k shares))

offer :: Word64 -> Datagram -> Queue -> Queue
offer now d q
  | admitted =
      q
        { peers = enter d.destination size (enter flow size (maybe (Seq.singleton w) (|> w)) . fromMaybe noTurns) q.peers,
          count = q.count + 1,
          used = q.used + size
        }
  | otherwise = q {dropped = q.dropped + 1}
  where
    w = Waiting d now
    size = cost d
    flow = (d.source, BS.foldl' (\ports byte -> ports `shiftL` 8 .|. fromIntegral byte) 0 (BS.take 4 d.contents))
    peer = held d.destination q.peers
    admitted =
      Kernel.admit
        (toInteger capacity)
        (toInteger q.used)
        (toInteger (maybe 0 (.backlog) peer))
        (toInteger (maybe 0 (.backlog) (peer >>= held flow . (.waiting))))
        (toInteger size)

-- The datagram counts as being sent until `sent`.
next :: Queue -> Maybe ((Word64, Datagram), Queue)
next q = do
  (w, rest) <- leave (leave pop) q.peers
  pure
    ( (w.arrived, w.datagram),
      q {peers = rest, count = q.count - 1, used = q.used - cost w.datagram, sending = Just w.arrived}
    )
  where
    pop = \case
      Empty -> Nothing
      w :<| rest -> Just (w, rest)

sent :: Queue -> Queue
sent q = q {sending = Nothing}

oldest :: Queue -> Maybe Word64
oldest q = case maybe id (:) q.sending [w.arrived | flows <- shares q.peers, w :<| _ <- shares flows] of
  [] -> Nothing
  times -> Just (minimum times)
  where
    shares (Turns _ s) = map (.waiting) (M.elems s)
