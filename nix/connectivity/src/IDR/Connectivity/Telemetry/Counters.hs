{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnboxedTuples #-}

-- Counters that packet paths can bump from any thread without a lock or an
-- allocation. A table has a cell for each value of its index type.
module IDR.Connectivity.Telemetry.Counters
  ( Table,
    newTable,
    add,
    set,
    cells,
    Histogram,
    newHistogram,
    observe,
    Distribution (..),
    distributions,
  )
where

import Control.Monad (forM, zipWithM_)
import Data.Ix (Ix (..))
import GHC.Exts
import GHC.IO (IO (..))

data Table i = Table (MutableByteArray# RealWorld)

newTable :: forall i. (Ix i, Bounded i) => IO (Table i)
newTable = IO $ \s0 -> case newByteArray# bytes s0 of
  (# s1, array #) -> case setByteArray# array 0# bytes 0# s1 of
    s2 -> (# s2, Table array #)
  where
    !(I# bytes) = 8 * rangeSize (minBound, maxBound :: i)

cell :: (Ix i, Bounded i) => i -> Int
cell = index (minBound, maxBound)
{-# INLINE cell #-}

add :: (Ix i, Bounded i) => Table i -> i -> Int -> IO ()
add (Table array) i (I# n) = case cell i of
  I# at -> IO $ \s -> case fetchAddIntArray# array at n s of (# s', _ #) -> (# s', () #)
{-# INLINE add #-}

set :: (Ix i, Bounded i) => Table i -> i -> Int -> IO ()
set (Table array) i (I# n) = case cell i of
  I# at -> IO $ \s -> case atomicWriteIntArray# array at n s of s' -> (# s', () #)
{-# INLINE set #-}

get :: (Ix i, Bounded i) => Table i -> i -> IO Int
get (Table array) i = case cell i of
  I# at -> IO $ \s -> case atomicReadIntArray# array at s of (# s', n #) -> (# s', I# n #)
{-# INLINE get #-}

cells :: (Ix i, Bounded i) => Table i -> IO [(i, Int)]
cells table = forM (range (minBound, maxBound)) $ \i -> (,) i <$> get table i

-- The last bucket holds what exceeds every bound.
newtype Bucket = Bucket Int deriving (Eq, Ord, Ix)

instance Bounded Bucket where
  minBound = Bucket 0
  maxBound = Bucket 11

data Histogram i = Histogram
  { bounds :: Table Bucket,
    counts :: Table (i, Bucket),
    totals :: Table i
  }

-- Eleven ascending upper bounds, in nanoseconds.
newHistogram :: (Ix i, Bounded i) => [Int] -> IO (Histogram i)
newHistogram limits = do
  bounds <- newTable
  zipWithM_ (set bounds) (range (minBound, maxBound)) (take 11 limits ++ [maxBound])
  Histogram bounds <$> newTable <*> newTable

observe :: (Ix i, Bounded i) => Histogram i -> i -> Int -> IO ()
observe h i elapsed = go 0
  where
    go n = do
      limit <- get h.bounds (Bucket n)
      if n == 11 || elapsed <= limit
        then add h.counts (i, Bucket n) 1 >> add h.totals i elapsed
        else go (n + 1)
{-# INLINE observe #-}

-- Cumulative counts beside their bounds in nanoseconds, as Prometheus has
-- them, without the count of all observations.
data Distribution = Distribution {below :: [(Int, Int)], count :: Int, total :: Int}

distributions :: (Ix i, Bounded i) => Histogram i -> IO [(i, Distribution)]
distributions h = do
  limits <- map snd <$> cells h.bounds
  forM (range (minBound, maxBound)) $ \i -> do
    found <- forM (range (minBound, maxBound)) $ \bucket -> get h.counts (i, bucket)
    let running = drop 1 (scanl (+) 0 found)
    Distribution (init (zip limits running)) (last running) <$> get h.totals i >>= \d -> pure (i, d)
