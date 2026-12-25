{-# LANGUAGE OverloadedStrings #-}

-- Follows the underlay service from any network namespace.
module IDR.Underlay.Client (follow) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM
import Control.Exception (bracket)
import Control.Monad (forever)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Underlay.Protocol
import Network.Socket

-- Keeps the service informed of the request and runs the action with each
-- state it sends. After a lost connection it connects again. Meanwhile the
-- caller knows nothing new and keeps what it had.
follow :: STM Request -> (State -> IO ()) -> IO a
follow request action = forever $ do
  outcome <- trySync session
  either (logLine . ("Lost the underlay service: " ++) . describe) pure outcome
  threadDelay 1000000
  where
    session = bracket (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
      connect sock (SockAddrUnix socketPath)
      withAsync (requests sock Nothing) $ \_ ->
        withMessages sock $ \next -> forever (next >>= action)
    -- What the client knows to be unhealthy follows the service's own
    -- answers, so on its own it is nothing new. A failed send also ends the
    -- connection's receiving side.
    requests sock sent = do
      wanted <- atomically $ do
        current <- request
        check (fmap relevant sent /= Just (relevant current))
        pure current
      sendMessage sock wanted
      requests sock (Just wanted)
    relevant r = (payload r, targets r)
