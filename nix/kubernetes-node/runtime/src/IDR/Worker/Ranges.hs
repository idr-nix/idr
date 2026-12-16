{-# LANGUAGE OverloadedStrings #-}

-- Host ID ranges, worker-local layout and the allocation of reservations.
-- UIDs and GIDs always use the same numbers.
module IDR.Worker.Ranges
  ( slotSize,
    Range (..),
    end,
    overlaps,
    subtractAll,
    aligned,
    total,
    allocate,
    Segment (..),
    segmentsOf,
    extends,
    toHost,
    mapLines,
    slotHost,
    parseSubordinate,
  )
where

import Data.Aeson
import Data.List (sortOn)
import Data.Maybe (mapMaybe)
import Text.Read (readMaybe)

-- One Pod slot, and the alignment of every reservation.
slotSize :: Integer
slotSize = 65536

data Range = Range {first :: Integer, count :: Integer} deriving (Eq, Ord, Show)

instance FromJSON Range where
  parseJSON = withObject "range" $ \o -> do
    r <- Range <$> o .: "first" <*> o .: "count"
    if first r >= 0 && count r > 0 && end r <= 4294967295
      then pure r
      else fail "range outside the 32-bit ID space"

instance ToJSON Range where
  toJSON r = object ["first" .= first r, "count" .= count r]

end :: Range -> Integer
end r = first r + count r

overlaps :: Range -> Range -> Bool
overlaps a b = first a < end b && first b < end a

total :: [Range] -> Integer
total = sum . map count

-- Free space: each range minus all others, sorted.
subtractAll :: [Range] -> [Range] -> [Range]
subtractAll pool used = sortOn first (concatMap (\r -> foldl cut [r] used) pool)
  where
    cut rs u = concatMap (minus u) rs
    minus u r
      | not (overlaps u r) = [r]
      | otherwise =
          [Range (first r) (first u - first r) | first u > first r]
            ++ [Range (end u) (end r - end u) | end u < end r]

-- Shrinks each range to whole slots at slot-aligned boundaries.
aligned :: [Range] -> [Range]
aligned = mapMaybe $ \r ->
  let start = ((first r + slotSize - 1) `div` slotSize) * slotSize
      stop = (end r `div` slotSize) * slotSize
   in if stop > start then Just (Range start (stop - start)) else Nothing

-- The kernel accepts up to 340 lines in a user namespace map. Keep room
-- for the worker's own line and the per-slot mount maps.
maxSegments :: Int
maxSegments = 64

-- Adds `needed` IDs to a reservation from free, slot-aligned ranges.
-- Prefers extending the last segment, then the lowest free space. A
-- contiguous reservation stays contiguous or fails.
allocate :: Bool -> Integer -> [Range] -> [Range] -> Either String [Range]
allocate contiguous needed existing free
  | needed <= 0 = Right existing
  | contiguous = case existing of
      [] -> case filter ((>= needed) . count) free of
        r : _ -> Right [Range (first r) needed]
        [] -> Left ("no contiguous free range of " ++ show needed ++ " IDs")
      [only] -> case filter ((== end only) . first) free of
        r : _ | count r >= needed -> Right [Range (first only) (count only + needed)]
        _ -> Left ("the IDs after the reservation are taken; a host-mode worker needs one contiguous range")
      _ -> Left "a host-mode worker needs one contiguous range; retire and recreate the worker"
  | otherwise = do
      let (extended, rest, remaining) = case (reverse existing, filter (\r -> Just (first r) == fmap end (lastMaybe existing)) free) of
            (lastSegment : earlier, adjacent : _) ->
              let taken = min needed (count adjacent)
               in ( reverse earlier ++ [Range (first lastSegment) (count lastSegment + taken)],
                    subtractAll free [Range (first adjacent) taken],
                    needed - taken
                  )
            _ -> (existing, free, needed)
          preferred = case filter ((>= remaining) . count) rest of
            r : _ -> r : filter (/= r) rest
            [] -> rest
          added = takeFrom remaining preferred
      if total added < remaining
        then Left ("only " ++ show (total rest) ++ " free IDs remain, " ++ show remaining ++ " are needed")
        else
          if length extended + length added > maxSegments
            then Left "the free IDs are too fragmented for one user namespace"
            else Right (extended ++ added)
  where
    lastMaybe xs = if null xs then Nothing else Just (last xs)
    takeFrom n _ | n <= 0 = []
    takeFrom _ [] = []
    takeFrom n (r : rs) = Range (first r) (min n (count r)) : takeFrom (n - min n (count r)) rs

-- A segment of the worker-local ID space and the host IDs behind it.
data Segment = Segment {inside :: Integer, host :: Integer, size :: Integer} deriving (Eq, Show)

instance ToJSON Segment where
  toJSON s = object ["inside" .= inside s, "host" .= host s, "count" .= size s]

instance FromJSON Segment where
  parseJSON = withObject "segment" $ \o -> Segment <$> o .: "inside" <*> o .: "host" <*> o .: "count"

-- Worker-local IDs follow the host segments in order, from 0.
segmentsOf :: [Range] -> [Segment]
segmentsOf = go 0
  where
    go _ [] = []
    go offset (r : rs) = Segment offset (first r) (count r) : go (offset + count r) rs

-- Whether a map keeps every ID of an earlier one.
extends :: [Segment] -> [Segment] -> Bool
extends new old = all (\o -> any (\n -> inside n == inside o && host n == host o && size n >= size o) new) old

toHost :: [Segment] -> Integer -> Maybe Integer
toHost segments n = case filter (\s -> inside s <= n && n < inside s + size s) segments of
  s : _ -> Just (n - inside s + host s)
  [] -> Nothing

mapLines :: [Segment] -> String
mapLines = concatMap (\s -> unwords (map show [inside s, host s, size s]) ++ "\n")

-- Host ID of the first ID of a worker-local slot range, if the whole slot
-- lies in one segment.
slotHost :: [Segment] -> Integer -> Maybe Integer
slotHost segments local = do
  start <- toHost segments local
  stop <- toHost segments (local + slotSize - 1)
  if stop - start == slotSize - 1 then Just start else Nothing

-- Lines of /etc/subuid or /etc/subgid: owner:first:count.
parseSubordinate :: String -> [Range]
parseSubordinate = mapMaybe parse . lines
  where
    parse line = case splitOn ':' line of
      [_, a, b] -> do
        start <- readMaybe a
        n <- readMaybe b
        if start >= 0 && n > 0 then Just (Range start n) else Nothing
      _ -> Nothing
    splitOn c s = case break (== c) s of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitOn c rest
