-- The sockets of one agentgateway process: its admin interface, its readiness
-- and its statistics, each a Unix socket in the process's directory.
module IDR.Agentgateway.Supervisor.Socket
  ( get,
    ready,
    dump,
    synchronized,
    Forwarder,
    newForwarder,
    forward,
  )
where

import Control.Concurrent (ThreadId, forkIO, forkIOWithUnmask, killThread, threadDelay)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Exception (bracket, finally, mask_, onException)
import Control.Monad (forM_, forever, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Agentgateway.Supervisor.Runtime (Runtime, processDirectory, serving)
import IDR.Common.Log (describe, logLine, trySync)
import Network.Socket qualified as S
import Network.Socket.ByteString qualified as SB
import System.FilePath ((</>))
import System.Timeout (timeout)

-- The status and body of the answer to a GET request, within the given
-- seconds. HTTP/1.0 keeps the body as it is, and ends it with the connection.
get :: FilePath -> String -> Int -> IO (Maybe (Int, ByteString))
get socket path seconds = fmap (either (const Nothing) id) . trySync . fmap (>>= parse) . timeout (seconds * 1000000) $
  bracket (S.socket S.AF_UNIX S.Stream S.defaultProtocol) S.close $ \connection -> do
    S.withFdSocket connection S.setCloseOnExecIfNeeded
    S.connect connection (S.SockAddrUnix socket)
    SB.sendAll connection (BC.pack ("GET " ++ path ++ " HTTP/1.0\r\nHost: localhost\r\n\r\n"))
    let receive chunks = do
          chunk <- SB.recv connection 65536
          if BS.null chunk then pure (BS.concat (reverse chunks)) else receive (chunk : chunks)
    receive []
  where
    parse answer = case BC.words (BC.takeWhile (/= '\r') answer) of
      _ : status : _ | Just (code, _) <- BC.readInt status -> Just (code, BS.drop 4 (snd (BS.breakSubstring "\r\n\r\n" answer)))
      _ -> Nothing

-- Whether the process is ready to serve.
ready :: Runtime -> Int -> IO Bool
ready run number = (== Just 200) . fmap fst <$> get (processDirectory run number </> "ready") "/healthz/ready" 2

-- The configuration that the process applied, as its admin interface tells.
dump :: Runtime -> Int -> IO (Maybe ByteString)
dump run number = (>>= \(status, body) -> if status == 200 then Just body else Nothing) <$> get (processDirectory run number </> "admin") "/config_dump" 5

-- Whether the process applied the configuration that it last read, as its
-- statistics tell.
synchronized :: Runtime -> Int -> IO Bool
synchronized run number = do
  answer <- get (processDirectory run number </> "stats") "/metrics" 5
  pure $ case answer of
    Just (200, body) -> "agentgateway_config_synchronized 1" `elem` BC.lines body
    _ -> False

-- The address that serves the statistics, what listens there, and how many
-- connections are being served.
data Forwarder = Forwarder (MVar (Maybe (Text, [(S.Socket, ThreadId)]))) (IORef Int)

newForwarder :: IO Forwarder
newForwarder = Forwarder <$> newMVar Nothing <*> newIORef 0

-- Serves the statistics of the process that serves at the address, which two
-- processes cannot both listen on: at each address that its name has. Tells
-- why when it cannot be listened on, which leaves the statistics unserved.
forward :: Runtime -> Forwarder -> Maybe Text -> IO (Maybe String)
forward run (Forwarder state busy) wanted = modifyMVar state $ \current -> case (current, wanted) of
  (Just (address, _), Just same) | address == same -> pure (current, Nothing)
  _ -> do
    forM_ (maybe [] snd current) $ \(listener, thread) -> killThread thread >> S.close listener
    case wanted of
      Nothing -> pure (Nothing, Nothing)
      Just address -> do
        opened <- trySync (listen address)
        case opened of
          Left failure -> do
            let failed = "The statistics are not served at " ++ T.unpack address ++ ": " ++ describe failure
            logLine failed
            pure (Nothing, Just failed)
          Right listeners -> do
            threads <- mapM (forkIO . accept) listeners
            pure (Just (address, zip listeners threads), Nothing)
  where
    listen address = do
      let (host, port) = T.breakOnEnd ":" address
          named = T.dropAround (`elem` ("[]" :: String)) (T.dropEnd 1 host)
          hints = S.defaultHints {S.addrFlags = [S.AI_PASSIVE], S.addrSocketType = S.Stream}
      -- Without a host, every address, which the IPv6 wildcard covers.
      found <- S.getAddrInfo (Just hints) (Just (if T.null named then "::" else T.unpack named)) (Just (T.unpack port))
      when (null found) (fail "no such address")
      let open opened [] = pure (reverse opened)
          open opened (info : rest) = do
            listener <- (S.openSocket info >>= \socket -> own socket >> bind socket info >> pure socket) `onException` mapM_ S.close opened
            open (listener : opened) rest
      open [] found
    bind listener info = flip onException (S.close listener) $ do
      S.setSocketOption listener S.ReuseAddr 1
      -- An IPv6 address of a name leaves its IPv4 one to a socket of its own.
      when (S.addrFamily info == S.AF_INET6 && specific info) (S.setSocketOption listener S.IPv6Only 1)
      S.bind listener (S.addrAddress info)
      S.listen listener 64
    -- The wildcard address alone serves both families; a name's does not.
    specific info = case S.addrAddress info of
      S.SockAddrInet6 _ _ host _ -> host /= (0, 0, 0, 0)
      _ -> False
    -- A connection that cannot be accepted, as for want of descriptors,
    -- leaves the next ones to be. Scrapers need few at once: more are closed
    -- unserved, so that peers cannot use up this program's descriptors.
    accept listener = forever $ do
      accepted <- trySync (S.accept listener)
      case accepted of
        Right (client, _) -> do
          own client
          -- A stop of this thread between counting and starting the relay
          -- would leave the count raised.
          mask_ $ do
            admitted <- atomicModifyIORef' busy (\served -> if served < 32 then (served + 1, True) else (served, False))
            if admitted
              then void (forkIOWithUnmask (\unmask -> unmask (relay client) `finally` (S.close client >> atomicModifyIORef' busy (\served -> (served - 1, ())))))
              else S.close client
        Left _ -> threadDelay 1000000
    relay client = do
      number <- serving run
      case number of
        Nothing -> pure ()
        Just process -> void . trySync . bracket (S.socket S.AF_UNIX S.Stream S.defaultProtocol) S.close $ \upstream -> do
          own upstream
          S.connect upstream (S.SockAddrUnix (processDirectory run process </> "stats"))
          -- A scrape is one request and its answer; ten seconds bound it.
          void . timeout 10000000 $ do
            void . forkIO . void . trySync $ copy client upstream
            copy upstream client
    -- A process that starts meanwhile does not get the socket: it would keep
    -- the address, or the connection, after this program closed it.
    own socket = S.withFdSocket socket S.setCloseOnExecIfNeeded
    copy from to = do
      chunk <- SB.recv from 65536
      unless (BS.null chunk) (SB.sendAll to chunk >> copy from to)
