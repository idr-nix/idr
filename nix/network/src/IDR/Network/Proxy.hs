-- The activation socket belongs to the caller's namespace. Target lookup
-- and connected datagram sockets belong to the destination namespace.
module IDR.Network.Proxy (relay) where

import Control.Applicative ((<|>))
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (concurrently_, race, race_)
import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Concurrent.STM
import Control.Exception (bracket, bracketOnError, finally)
import Control.Monad (forever, unless, void, when)
import Data.ByteString (ByteString)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (encodeState)
import Network.Socket
import Network.Socket.ByteString qualified as S
import System.IO.Error (catchIOError)
import System.Systemd.Daemon (getActivatedSockets)

-- Datagrams for the target, the time of the last datagram in either
-- direction, and the time since which the target owes an answer.
data Session = Session (TBQueue ByteString) (TVar Double) (TVar (Maybe Double))

relay :: String -> String -> Int -> Int -> FilePath -> IO ()
relay host port idle limit file = do
  incoming <- fromMaybe [] <$> getActivatedSockets
  listener <- case incoming of
    [s] -> pure s
    _ -> fail "Expected one datagram socket"
  kind <- getSocketType listener
  unless (kind == Datagram && idle > 0 && limit > 0) (fail "Invalid datagram proxy")
  withFdSocket listener setNonBlockIfNeeded
  sessions <- newTVarIO M.empty
  drops <- newTVarIO (0 :: Integer)
  count <- newTVarIO (0 :: Integer)
  -- One lookup at a time, at most once a second, serves all silent sessions.
  lastLookup <- newMVar Nothing
  let refresh = modifyMVar lastLookup $ \previous -> do
        now <- getMonotonicTime
        case previous of
          Just (done, found) | now - done < 1 -> pure (previous, found)
          _ -> do
            found <- either (\err -> Nothing <$ logLine (describe err)) (pure . Just) =<< trySync resolve
            done <- getMonotonicTime
            pure (Just (done, found), found)
      stats = do
        dest <- privateFile file
        let loop previous = do
              current <- atomically $ (,,) <$> (M.size <$> readTVar sessions) <*> readTVar count <*> readTVar drops
              unless (previous == Just current) $ write Atomic (Just 0o644) dest (encodeState 1 current)
              threadDelay 5000000
              loop (Just current)
        loop Nothing
      receive = forever $ do
        (client, packet, controls, _) <- S.recvMsg listener 65535 128 mempty
        -- A single client can use more than one local address of a
        -- wildcard socket. Each destination needs its own reply source.
        let info = filter (\c -> cmsgId c `elem` [CmsgIdIPv4PktInfo, CmsgIdIPv6PktInfo]) controls
            key = (client, map cmsgData info)
        now <- getMonotonicTime
        new <- atomically $ do
          active <- readTVar sessions
          let discard = Nothing <$ modifyTVar' drops (+ 1)
          modifyTVar' count (+ 1)
          case M.lookup key active of
            Just (Session queue seen unanswered) -> do
              full <- isFullTBQueue queue
              if full
                then discard
                else Nothing <$ (writeTBQueue queue packet >> writeTVar seen now >> modifyTVar' unanswered (<|> Just now))
            Nothing | M.size active >= limit -> discard
            Nothing -> do
              s@(Session queue _ _) <- Session <$> newTBQueue 16 <*> newTVar now <*> newTVar (Just now)
              writeTBQueue queue packet
              writeTVar sessions (M.insert key s active)
              pure (Just s)
        case new of
          Nothing -> pure ()
          Just session@(Session _ seen _) -> void . forkIO $ do
            -- A replacement may already own the key when cleanup runs.
            let retire = modifyTVar' sessions (M.update (\s@(Session _ active _) -> if active == seen then Nothing else Just s) key)
            result <- trySync (serve listener client info session refresh retire `finally` atomically retire)
            case result of
              Left err -> atomically (modifyTVar' drops (+ 1)) >> logLine (describe err)
              Right () -> pure ()
  concurrently_ stats receive
  where
    resolve = getAddrInfo (Just defaultHints {addrSocketType = Datagram}) (Just host) (Just port)
    serve listener client info (Session queue seen unanswered) refresh retire = resolve >>= connected
      where
        open [] = fail ("No address for " ++ host)
        open (target : rest) =
          let attempt = bracketOnError (openSocket target) close $ \s -> do
                connect s (addrAddress target)
                pure (s, addrAddress target)
           in if null rest then attempt else catchIOError attempt (const (open rest))
        connected addresses = do
          moved <- bracket (open addresses) (close . fst) $ \(upstream, current) -> do
            let sendPackets = forever (atomically (readTBQueue queue) >>= S.send upstream)
                replies = forever $ do
                  packet <- S.recv upstream 65535
                  now <- getMonotonicTime
                  atomically (writeTVar seen now >> writeTVar unanswered Nothing)
                  void (S.sendMsg listener client [packet] info mempty)
            race (race_ untilIdle (concurrently_ sendPackets replies)) (untilMoved current)
          either pure connected moved
        remaining since now = floor ((since + fromIntegral idle - now) * 1000000)
        untilIdle = do
          now <- getMonotonicTime
          delay <- atomically $ do
            delay <- (`remaining` now) <$> readTVar seen
            delay <$ when (delay <= 0) retire
          when (delay > 0) (threadDelay delay >> untilIdle)
        -- A client that keeps sending keeps its session. Look the name up
        -- again when the target is silent, but leave the target only for
        -- another address: it may never answer in this protocol.
        untilMoved current = do
          since <- atomically (readTVar unanswered >>= maybe retry pure)
          delay <- remaining since <$> getMonotonicTime
          if delay > 0
            then threadDelay delay >> untilMoved current
            else do
              found <- refresh
              now <- getMonotonicTime
              silent <- atomically $ do
                silent <- (== Just since) <$> readTVar unanswered
                silent <$ when silent (writeTVar unanswered (Just now))
              case found of
                Just addresses | silent && current `notElem` map addrAddress addresses -> pure addresses
                _ -> untilMoved current
