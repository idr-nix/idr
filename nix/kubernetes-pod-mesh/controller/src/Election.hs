{-# LANGUAGE OverloadedStrings #-}

-- The mesh lease that lets one replica act at a time.
module Election (held, whileHeld) where

import Control.Concurrent
import Control.Concurrent.Async (race)
import Control.Monad (unless, void)
import Data.Aeson (Value (..), decodeStrict')
import Data.ByteString.Char8 qualified as B
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (readOptionalFile)
import IDR.Kubernetes.Client (field)
import System.FilePath (takeDirectory)
import System.INotify (EventVariety (CloseWrite, Delete, MoveIn), addWatch, withINotify)
import System.Timeout (timeout)

lease :: FilePath
lease = "/run/idr-mesh/leases/controller.json"

-- Seconds for which the lease is certainly ours, none without it.
remaining :: IO Double
remaining = do
  current <- (>>= decodeStrict') <$> readOptionalFile lease
  now <- getPOSIXTime
  pure $ case current of
    Just v | field v "version" == Number 1, field v "held" == Bool True, Number end <- field v "until" -> max 0 (realToFrac end - realToFrac now)
    _ -> 0

held :: IO Bool
held = (> 0) <$> remaining

-- Waits for the lease and returns once it is lost, with the action cancelled.
whileHeld :: IO a -> IO a
whileHeld act = withINotify $ \watch -> do
  wake <- newEmptyMVar
  void (addWatch watch [MoveIn, Delete, CloseWrite] (B.pack (takeDirectory lease)) (const (void (tryPutMVar wake ()))))
  let acquire = held >>= \ours -> unless ours (takeMVar wake >> acquire)
      lost = do
        left <- remaining
        if left > 0 then timeout (ceiling (left * 1_000_000)) (takeMVar wake) >> lost else pure ()
  forever' (acquire >> race lost act)
  where
    forever' step = step >>= either (const (fail "Another replica holds the controller lease")) pure
