-- The activation socket belongs to the caller's namespace. Target lookup
-- and connected datagram sockets belong to the destination namespace.
module IDR.Network.Proxy (relay) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (concurrently_, race)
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

data Session = Session (TBQueue ByteString) (TVar Double)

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
  let stats = do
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
            Just (Session queue seen) -> do
              full <- isFullTBQueue queue
              if full then discard else Nothing <$ (writeTBQueue queue packet >> writeTVar seen now)
            Nothing | M.size active >= limit -> discard
            Nothing -> do
              s@(Session queue _) <- Session <$> newTBQueue 16 <*> newTVar now
              writeTBQueue queue packet
              writeTVar sessions (M.insert key s active)
              pure (Just s)
        case new of
          Nothing -> pure ()
          Just session@(Session _ seen) -> void . forkIO $ do
            -- A replacement may already own the key when cleanup runs.
            let retire = modifyTVar' sessions (M.update (\s@(Session _ active) -> if active == seen then Nothing else Just s) key)
            result <- trySync (serve listener client info session retire `finally` atomically retire)
            case result of
              Left err -> atomically (modifyTVar' drops (+ 1)) >> logLine (describe err)
              Right () -> pure ()
  concurrently_ stats receive
  where
    serve listener client info (Session queue seen) retire = do
      let hints = defaultHints {addrSocketType = Datagram}
      addresses <- getAddrInfo (Just hints) (Just host) (Just port)
      let open [] = fail ("No address for " ++ host)
          open (target : rest) =
            let attempt = bracketOnError (openSocket target) close $ \s -> do
                  connect s (addrAddress target)
                  pure s
             in if null rest then attempt else catchIOError attempt (const (open rest))
      bracket (open addresses) close $ \upstream -> do
        let sendPackets = forever (atomically (readTBQueue queue) >>= S.send upstream)
            replies = forever $ do
              packet <- S.recv upstream 65535
              now <- getMonotonicTime
              atomically (writeTVar seen now)
              void (S.sendMsg listener client [packet] info mempty)
            run = concurrently_ sendPackets replies
            untilIdle = do
              now <- getMonotonicTime
              remaining <- atomically $ do
                lastSeen <- readTVar seen
                let delay = floor ((lastSeen + fromIntegral idle - now) * 1000000)
                when (delay <= 0) retire
                pure delay
              when (remaining > 0) (threadDelay remaining >> untilIdle)
        void (race untilIdle run)
