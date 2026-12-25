module IDR.Underlay.Watch (watchAddresses) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM
import Control.Exception (SomeException)
import Control.Monad (forever)
import Data.Either (isLeft)
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (trySync)
import IDR.Underlay.Addresses (HostAddresses, collect)
import Network.Socket (Socket, setNonBlockIfNeeded, withFdSocket)
import Network.Socket.ByteString (recv)

-- Collects at the start and after notifications on the netlink socket, which
-- its owner has subscribed to links, addresses, routes, rules and nexthops.
-- The action gets each result and how many seconds the collection took. A
-- failed collection is repeated after a second.
watchAddresses :: Socket -> (Double -> Either SomeException HostAddresses -> IO ()) -> IO a
watchAddresses netlink action = do
  -- Receive through the IO manager, which needs a non-blocking descriptor.
  withFdSocket netlink setNonBlockIfNeeded
  pending <- newTVarIO True
  withAsync (receive pending) $ \_ -> forever $ do
    atomically (readTVar pending >>= check >> writeTVar pending False)
    started <- getMonotonicTime
    outcome <- trySync collect
    ended <- getMonotonicTime
    action (ended - started) outcome
    if isLeft outcome
      then threadDelay 1000000 >> atomically (writeTVar pending True)
      else pure ()
  where
    -- Each message only marks the host state for another collection, so an
    -- overrun that loses messages is covered as well.
    receive pending = forever $ do
      received <- trySync (recv netlink 65536)
      atomically (writeTVar pending True)
      -- A persistent failure must not collect in a loop.
      either (const (threadDelay 5000000)) (const (pure ())) received
