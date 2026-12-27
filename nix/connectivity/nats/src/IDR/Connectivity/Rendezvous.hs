-- | Exchanges small messages between machines through a NATS server that all of
-- them can reach. The server is trusted to deliver messages, not to vouch for
-- them: payloads arrive as anyone with the group's password sent them.
module IDR.Connectivity.Rendezvous
  ( Server (..),
    run,
    runServers,
    statuses,
    maximumPayload,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Concurrent.STM
import Control.Exception (IOException, throwIO, try)
import Control.Monad (forever, guard, replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B8
import Data.Char (toLower)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (nub, partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set qualified as S
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import IDR.Common.File (readRegularFile)
import IDR.Connectivity.Rendezvous.Connection
import IDR.Connectivity.Rendezvous.Protocol
import System.Random (randomRIO)

-- | The largest payload that is sent or delivered, in bytes.
maximumPayload :: Int
maximumPayload = 65_536

-- | Every status that 'run' reports.
statuses :: [String]
statuses = [connected, backoff, permission, tooLarge, serverLimit, invalidSubject, serverError] ++ map word [minBound ..]

connected, backoff, permission, tooLarge, serverLimit, invalidSubject, serverError :: String
connected = "connected"
backoff = "backoff"
permission = "permission"
tooLarge = "payload"
serverLimit = "limit"
invalidSubject = "subject"
serverError = "error"

word :: Failure -> String
word = map toLower . show

-- | Stays connected until cancelled.
--
-- The transaction returns the subjects to be subscribed to at the moment. The
-- queue holds what to publish, as subjects and payloads. It is read only while
-- connected, and what was read is lost if the connection ends. A subject is
-- @idr.connectivity.@ and one token of letters, digits, @-@ and @_@.
--
-- The first callback takes the subject and payload of a message that arrived,
-- the second a status. Neither may block or throw.
run ::
  Server ->
  STM [ByteString] ->
  TBQueue (ByteString, ByteString) ->
  (ByteString -> ByteString -> IO ()) ->
  (String -> IO ()) ->
  IO ()
run server wanted outgoing receive report = runServers [(server, report)] wanted outgoing receive

type Broker = (Server, String -> IO (), Maybe Login)

-- | Stay with the first working broker. A connection failure advances to
-- the next broker, as does a broker that forbids the required subjects
-- or cannot carry a publication. Only "connected" and "backoff" mark
-- changes in connection state. Back off only after a complete pass.
runServers ::
  [(Server, String -> IO ())] ->
  STM [ByteString] ->
  TBQueue (ByteString, ByteString) ->
  (ByteString -> ByteString -> IO ()) ->
  IO ()
runServers [] _ _ _ = pure ()
runServers servers wanted outgoing receive = go 0 [(s, f, Nothing) | (s, f) <- servers]
  where
    go :: Int -> [Broker] -> IO ()
    go failures hosts = do
      results <- mapM connectTo hosts
      let failures' = if any ((>= 60) . fst) results then 0 else failures
          longest = min 60 (2 * 2 ^ min 5 failures') :: Double
      -- Clients that lost the same server spread over the whole wait.
      pause 0.25 longest
      go (failures' + 1) (map snd results)
    connectTo :: Broker -> IO (Word64, Broker)
    connectTo (server, report, accepted) = do
      let status result = do
            report result
            when (hasAlternative && result `elem` [permission, serverLimit]) (throwIO Refused)
      end <- attempt server accepted $ \connection onConnected ->
        exchange connection wanted outgoing receive status (report connected *> onConnected)
      report (word end.failure)
      report backoff
      pure (end.lasted, (server, report, end.login))
    hasAlternative = not (null (drop 1 servers))

pause :: Double -> Double -> IO ()
pause shortest longest = randomRIO (shortest, longest) >>= threadDelay . round . (* 1_000_000)

data End = End
  { failure :: Failure,
    -- The login to try first next time.
    login :: Maybe Login,
    -- For how many seconds messages could be exchanged.
    lasted :: Word64
  }

-- Tries each user with each password, one connection after another, until the
-- server accepts one. The files are read again each time, so that a rotation
-- needs no restart.
attempt :: Server -> Maybe Login -> (Connection -> IO () -> IO ()) -> IO End
attempt server accepted use =
  try (trust server) >>= \case
    Left failure -> pure (End failure accepted 0)
    Right roots -> logins server >>= go roots . preferred
  where
    preferred = uncurry (++) . partition ((== accepted) . Just)
    go roots = \case
      [] -> pure (End Password accepted 0)
      candidate : rest -> do
        since <- newIORef Nothing
        result <- try . withConnection server roots $ \connection -> do
          authenticate connection candidate
          use connection (getMonotonicTimeNSec >>= writeIORef since . Just)
        now <- getMonotonicTimeNSec
        start <- readIORef since
        let failure = either id (const Closed) result
        case start of
          Just at -> pure (End failure (Just candidate) ((now - at) `div` 1_000_000_000))
          Nothing
            | failure == Auth && not (null rest) -> pause 0.25 1 *> go roots rest
            | otherwise -> pure (End failure accepted 0)

logins :: Server -> IO [Login]
logins server = do
  passwords <- traverse passwordIn (server.passwordFile : maybe [] pure server.previousPasswordFile)
  pure [Login (server.group <> suffix) password | password <- nub (catMaybes passwords), suffix <- ["-a", "-b"]]
  where
    passwordIn path = either (\(_ :: IOException) -> Nothing) parse <$> try (readRegularFile path)
    parse bytes = do
      password <- either (const Nothing) Just (T.decodeUtf8' (B8.dropWhileEnd (`elem` ("\r\n" :: String)) bytes))
      -- The server accepts no longer line than 4 KiB.
      password <$ guard (not (T.null password) && BS.length bytes <= 1024)

authenticate :: Connection -> Login -> IO ()
authenticate connection candidate = limited 10 $ do
  -- One write: the server closes the connection when it refuses the login, and
  -- its answer could be lost if more arrived after that.
  send connection (connect candidate <> ping)
  answer
  where
    answer =
      receive' connection >>= \case
        Pong -> pure ()
        Ping -> send connection pong *> answer
        Ok -> answer
        Info _ -> answer
        Error message
          | any (`BS.isInfixOf` B8.map toLower message) ["authorization violation", "authentication expired", "authentication revoked"] -> throwIO Auth
          | otherwise -> throwIO Refused
        Message {} -> throwIO Protocol

receive' :: Connection -> IO Line
receive' connection = receiveLine connection >>= maybe (throwIO Protocol) pure . parseLine

-- What the reader tells the writer, and the subscriptions, which only the
-- writer changes.
data Session = Session
  { pongDue :: TVar Bool,
    heard :: TVar Bool,
    subscriptions :: TVar (Map Sid Subject)
  }

exchange ::
  Connection ->
  STM [ByteString] ->
  TBQueue (ByteString, ByteString) ->
  (ByteString -> ByteString -> IO ()) ->
  (String -> IO ()) ->
  IO () ->
  IO ()
exchange connection wanted outgoing receive report onConnected = do
  session <- Session <$> newTVarIO False <*> newTVarIO True <*> newTVarIO M.empty
  race_ (reader session) (writer session)
  where
    reader session = forever $ do
      line <- receive' connection
      atomically $ writeTVar session.heard True
      case line of
        Ping -> atomically $ writeTVar session.pongDue True
        Pong -> pure ()
        Ok -> pure ()
        Info _ -> pure ()
        Error message
          | "permissions violation" `BS.isInfixOf` B8.map toLower message -> report permission
          -- The server closes the connection itself where the error is fatal.
          | otherwise -> report serverError
        Message name sid size
          | size > maximumPayload -> discard connection size *> report tooLarge
          | otherwise -> do
              payload <- receiveExactly connection size
              -- A message can still arrive after its subscription ended.
              known <- M.lookup sid <$> readTVarIO session.subscriptions
              when (fmap subjectBytes known == Just name) $ receive name payload

    writer session = do
      beat <- nextBeat
      names <- atomically wanted
      sid <- follow session names 1
      onConnected
      serve session names sid beat

    nextBeat = registerDelay 30_000_000

    serve session names sid beat = do
      (names', answer, probe, messages) <- atomically $ do
        names' <- wanted
        answer <- swapTVar session.pongDue False
        probe <- readTVar beat
        messages <- catMaybes <$> replicateM 16 (tryReadTBQueue outgoing)
        check (names' /= names || answer || probe || not (null messages))
        pure (names', answer, probe, messages)
      sid' <- if names' == names then pure sid else follow session names' sid
      when answer $ send connection pong
      publications <- catMaybes <$> traverse publication messages
      unless (null publications) $ send connection (mconcat publications)
      if probe
        then do
          alive <- atomically $ swapTVar session.heard False
          unless alive $ throwIO Stale
          send connection ping
          nextBeat >>= serve session names' sid'
        else serve session names' sid' beat

    -- Subscribes to what is new and ends what is no longer wanted. Returns the
    -- next free number.
    follow session names sid = do
      let subjects = mapMaybe subject names
      when (length subjects < length names) $ report invalidSubject
      (ended, new) <- atomically $ do
        current <- readTVar session.subscriptions
        let desired = S.fromList subjects
            (kept, ended) = M.partition (`S.member` desired) current
            new = M.fromList (zip [sid ..] (S.toList (desired S.\\ S.fromList (M.elems kept))))
        writeTVar session.subscriptions (kept <> new)
        pure (M.keys ended, new)
      unless (null ended && M.null new) $
        send connection (foldMap unsubscribe ended <> M.foldMapWithKey (flip subscribe) new)
      pure (sid + M.size new)

    publication (name, payload) = case subject name of
      Nothing -> Nothing <$ report invalidSubject
      Just to
        | BS.length payload > maximumPayload -> Nothing <$ report tooLarge
        | Just limit <- connection.serverPayload, BS.length payload > limit -> Nothing <$ report serverLimit
        | otherwise -> pure (Just (publish to payload))
