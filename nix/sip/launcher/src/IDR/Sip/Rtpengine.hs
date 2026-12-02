-- Runs a SIP gateway's rtpengine with an interface for each public address
-- family and one for the mesh. It is apart from the supervisor, so that
-- changes to the supervisor and Kamailio leave rtpengine and the calls'
-- media alone.
--
-- rtpengine keeps its calls in the gateway's Valkey, in database 1 or 2. A
-- reload starts a new rtpengine on the other database, which takes the
-- running one's calls over as a standby does, from its keyspace: it opens
-- their ports and the control port, which rtpengine opens with SO_REUSEADDR,
-- so that their packets reach the new one from then on, and the old one
-- stops. After a restart, rtpengine restores the calls of the database that
-- has them, which stop for as long as the restart takes. Restored calls keep
-- their SRTP packet indexes, the keys of their DTLS handshakes and their
-- conversions of DTMF (rtpengine-restore.patch). Valkey's database 0 names
-- the database of the rtpengine that owns the calls.
--
-- The directory holds the gateway's configuration, gateway.json among it. In
-- \$RUNTIME_DIRECTORY: current.json, the running rtpengine; requested, what
-- reload asks for.
module IDR.Sip.Rtpengine
  ( run,
    stop,
    reload,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.!=), (.:), (.:?), (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Sip.Network
import IDR.Sip.Stored (Stored (..), cached, formatVersion, store, stored)
import IDR.Sip.Valkey
import MAlonzo.Code.IDR.Sip.Rtpengine.Foreign (retryAfter)
import Network.Socket qualified as S
import Network.Socket.ByteString qualified as SB
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnv)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Posix.Process (executeFile)
import System.Posix.Signals (nullSignal, sigHUP, sigKILL, signalProcess)
import System.Posix.Types (ProcessID)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)

-- The two databases of calls: the running rtpengine's, and the one that the
-- next rtpengine takes them over in.
data Database = One | Two deriving (Eq)

other :: Database -> Database
other One = Two
other Two = One

index :: Database -> Int
index One = 1
index Two = 2

named :: Integer -> Maybe Database
named 1 = Just One
named 2 = Just Two
named _ = Nothing

instance FromJSON Database where
  parseJSON value = parseJSON value >>= maybe (fail "a database of calls is 1 or 2") pure . named

instance ToJSON Database where
  toJSON = toJSON . index

-- The running rtpengine, the last request that it handled, and whether, when
-- and how often in a row that request's handover failed.
data Current = Current {database :: Database, pid :: ProcessID, handled :: Integer, failed :: Bool, failedAt :: Integer, failures :: Integer}

instance FromJSON Current where
  parseJSON = withObject "current" $ \o ->
    Current <$> o .: "database" <*> (fromInteger <$> o .: "pid") <*> o .: "handled" <*> o .:? "failed" .!= False <*> o .:? "failedAt" .!= 0 <*> o .:? "failures" .!= 1

instance ToJSON Current where
  toJSON current = object ["database" .= database current, "pid" .= toInteger (pid current), "handled" .= handled current, "failed" .= failed current, "failedAt" .= failedAt current, "failures" .= failures current]

-- A request to hand the calls over to a new rtpengine, of a launcher and an
-- executable. Every version of the format has these three, by which a running
-- launcher gives way to a newer one.
data Request = Request {request :: Integer, launcher :: FilePath, executable :: FilePath}

instance FromJSON Request where
  parseJSON = withObject "request" $ \o -> Request <$> o .: "id" <*> o .: "launcher" <*> o .: "executable"

instance ToJSON Request where
  toJSON asked = object ["version" .= formatVersion, "id" .= request asked, "launcher" .= launcher asked, "executable" .= executable asked]

data Media = Media {from :: Int, to :: Int}

data Gateway = Gateway Media [Text] Bool

instance FromJSON Gateway where
  parseJSON = withObject "gateway" $ \o -> do
    media <- o .: "media"
    Gateway <$> (Media <$> media .: "from" <*> media .: "to") <*> o .:? "privateAddresses" .!= [] <*> o .:? "recovery" .!= False

ngPort, cliPort :: Int
ngPort = 2223
-- Each database's rtpengine has its own command line port.
cliPort = 9900

seconds :: IO Integer
seconds = floor <$> getPOSIXTime

decoded :: (FromJSON a) => FilePath -> IO (Maybe a)
decoded file = either (const Nothing) (either (const Nothing) Just . eitherDecodeStrict') <$> trySync (BS.readFile file)

save :: (ToJSON a) => FilePath -> a -> IO ()
save file value = do
  target <- privateFile file
  write Atomic Nothing target (BL.toStrict (encode value))

-- The database of the rtpengine that owns the calls, or nothing when none
-- does yet; fails when Valkey does not say.
owner :: IO (Maybe Database)
owner = do
  got <- valkey 0 ["get", "idr-sip:database"]
  case got of
    Just (Bulk Nothing) -> pure Nothing
    Just (Bulk (Just value)) | Just (number, "") <- BC.readInteger value, Just found <- named number -> pure (Just found)
    _ -> fail "Valkey does not say which database has the calls"

-- Whether Valkey took it.
setOwner :: Database -> IO Bool
setOwner to' = (== Just (Status "OK")) <$> valkey 0 ["set", "idr-sip:database", BC.pack (show (index to'))]

flush :: Database -> IO ()
flush of' = void (valkey (index of') ["flushdb"])

-- The calls in an rtpengine's database, or nothing when Valkey does not say.
saved :: Database -> IO (Maybe Integer)
saved of' = do
  got <- valkey (index of') ["dbsize"]
  pure $ case got of
    Just (Number size) -> Just size
    _ -> Nothing

-- A command on the command line port of a database's rtpengine, which
-- answers and closes the connection; nothing when it does not within five
-- seconds.
cli :: Database -> ByteString -> IO (Maybe ByteString)
cli of' asked = do
  answered <- timeout 5000000 (trySync ask)
  pure $ case answered of
    Just (Right found) -> Just found
    _ -> Nothing
  where
    ask = bracket (S.socket S.AF_INET S.Stream S.defaultProtocol) S.close $ \connection -> do
      S.connect connection (S.SockAddrInet (fromIntegral (cliPort + index of')) (S.tupleToHostAddress (127, 0, 0, 1)))
      SB.sendAll connection (asked <> "\n")
      let collect have = do
            received <- SB.recv connection 4096
            if BS.null received then pure have else collect (have <> received)
      collect BS.empty

-- The number after a label in an answer, and spaces if any.
numberAfter :: ByteString -> ByteString -> Maybe Integer
numberAfter label answer = case BS.breakSubstring label answer of
  (_, found) | not (BS.null found) -> fst <$> BC.readInteger (BC.dropWhile isSpace (BS.drop (BS.length label) found))
  _ -> Nothing

-- The calls of a database's rtpengine, or nothing when it does not answer.
sessions :: Database -> IO (Maybe Integer)
sessions of' = (>>= numberAfter "Current sessions total:") <$> cli of' "list numsessions"

-- The calls that a database's rtpengine has ended, or nothing.
ended :: Database -> IO (Maybe Integer)
ended of' = (>>= total) <$> cli of' "list totals"
  where
    total answer = case BS.breakSubstring "Total managed sessions" answer of
      (_, found) | not (BS.null found) -> numberAfter ":" (BC.takeWhile (/= '\n') found)
      _ -> Nothing

alive :: ProcessID -> IO Bool
alive process = either (const False) (const True) <$> trySync (signalProcess nullSignal process)

pidOf :: FilePath -> IO (Maybe ProcessID)
pidOf file = do
  written <- readOptionalFile file
  pure (written >>= fmap (fromInteger . fst) . BC.readInteger . BC.dropWhile isSpace)

-- Starts rtpengine on a database, in the background, and returns its PID,
-- or nothing when it does not start. With a previous database, it takes over
-- the calls of that one's rtpengine.
start :: FilePath -> FilePath -> Database -> Maybe Database -> IO (Maybe ProcessID)
start directory program on previous = do
  Gateway media private recovery <- decoded (directory </> "gateway.json") >>= maybe (fail "gateway.json does not tell the media ports") pure
  network <- addresses private
  runtime <- getEnv "RUNTIME_DIRECTORY"
  let interface name link address = (\l a -> "--interface=" ++ name ++ "/" ++ T.unpack l ++ "!" ++ T.unpack a) <$> link <*> address
      interfaces =
        catMaybes
          [ interface "public4" (link4 network) (public4 (public network)),
            interface "public6" (link6 network) (public6 (public network)),
            Just ("--interface=mesh/" ++ T.unpack (mesh network))
          ]
      valkeyAt = "127.0.0.1:6379"
      standby = case previous of
        Just earlier -> ["--redis-subscribe=" ++ valkeyAt, "--subscribe-keyspace=" ++ show (index earlier), "--active-switchover"]
        Nothing -> []
      -- A call that has no media either way for a minute ends: the current
      -- Kamailio of the gateway, at its mesh port, sends BYE to both sides.
      -- A command that Valkey does not answer fails after a second.
      timeouts = ["--timeout=60", "--b2b-url=http://[" ++ T.unpack (mesh network) ++ "]:5060/RPC2", "--xmlrpc-format=2", "--redis-cmd-timeout=1000"]
      pidfile = runtime </> ("rtpengine-" ++ show (index on) ++ ".pid")
      -- Calls that Kamailio has recorded leave their metadata here, with
      -- their SDP and its keys, which only the gateway's recording daemon reads,
      -- as one of rtpengine's group.
      spool = runtime </> "recordings"
  -- Each key of the active media database is one session. Count them
  -- before a cold restore so Kamailio only starts once media is available.
  expected <-
    if recovery && previous == Nothing
      then saved on >>= maybe (fail "The recovery store did not report its media sessions") pure
      else pure 0
  removeIfExists pidfile
  createDirectoryIfMissing True spool
  setFileMode spool 0o750
  (status, _, errors) <-
    readProcessWithExitCode
      program
      ( ["--table=-1", "--no-fallback"]
          ++ interfaces
          ++ ["--listen-ng=127.0.0.1:" ++ show ngPort, "--listen-cli=127.0.0.1:" ++ show (cliPort + index on), "--port-min=" ++ show (from media), "--port-max=" ++ show (to media), "--tos=184", "--delete-delay=0"]
          ++ timeouts
          ++ ["--recording-dir=" ++ spool, "--recording-method=proc", "--redis=" ++ valkeyAt ++ "/" ++ show (index on), "--pidfile=" ++ pidfile]
          ++ standby
      )
      ""
  if status /= ExitSuccess
    then logLine ("rtpengine did not start: " ++ trim errors) >> pure Nothing
    else do
      let wait :: Int -> IO (Maybe ProcessID)
          wait 0 = do
            pidOf pidfile >>= mapM_ end
            logLine ("rtpengine on database " ++ show (index on) ++ " did not become ready with " ++ show expected ++ " saved sessions")
            pure Nothing
          wait left = do
            written <- pidOf pidfile
            answers <- maybe False (>= expected) <$> sessions on
            if isJust written && answers then pure written else threadDelay 250000 >> wait (left - 1)
      wait 40
  where
    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace

-- Ends an rtpengine at once: on SIGHUP it exits without closing its calls,
-- whose DTLS sessions, which peers would close too, the next one goes on with.
end :: ProcessID -> IO ()
end process = do
  void (trySync (signalProcess sigHUP process))
  let wait :: Int -> IO ()
      wait left = do
        running <- alive process
        when running $ if left == 0 then void (trySync (signalProcess sigKILL process)) else threadDelay 250000 >> wait (left - 1)
  wait 40

saveCurrent :: Current -> IO ()
saveCurrent current = do
  runtime <- getEnv "RUNTIME_DIRECTORY"
  store (runtime </> "current.json") current

-- The running one after a handover of a request failed, with the count of
-- the request's failures.
failedOn :: Current -> Integer -> IO Current
failedOn current asked = do
  time <- seconds
  pure current {handled = asked, failed = True, failedAt = time, failures = if handled current == asked && failed current then failures current + 1 else 1}

-- The new rtpengine on the other database takes the calls over, and the
-- running one stops. Returns the one that runs then.
handOver :: FilePath -> FilePath -> Current -> Integer -> IO Current
handOver directory program current asked = do
  let next = other (database current)
  flush next
  -- The calls as they are now, with their SRTP packet counts, which
  -- rtpengine writes on signalling only.
  void (cli (database current) "active")
  started <- start directory program next (Just (database current))
  case started of
    Nothing -> do
      flush next
      logLine "the new rtpengine did not start; the running one goes on"
      failedOn current asked
    Just process -> do
      -- Once it has restored the running one's calls, with their ports.
      -- Their signalling goes to it since it started: it has each of them,
      -- or has ended it, which it counts for calls that it owns. A check
      -- that fails stops the new one as a refusal does.
      checked <- trySync $ do
        void (cli next "active")
        calls <- sessions (database current)
        deadline <- (+ 5) <$> seconds
        let wait = do
              has <- fromMaybe (-1) <$> sessions next
              gone <- fromMaybe 0 <$> ended next
              time <- seconds
              running <- alive process
              if maybe True (has + gone >=) calls || time > deadline || not running then pure (has, gone) else threadDelay 250000 >> wait
        (has, gone) <- wait
        running <- alive process
        -- It owns them, in its own database, before the running one stops;
        -- otherwise the running one goes on with them. Its database has
        -- them all: a write that Valkey failed leaves a call out.
        let restored = running && has >= 0 && maybe False (has + gone >=) calls
        active <- if restored then isJust <$> cli next "active" else pure False
        kept <- if active then maybe False (>= has) <$> saved next else pure False
        taken <- if kept then setOwner next else pure False
        pure (taken, has, gone, calls)
      (taken, has, gone, calls) <- case checked of
        Right found -> pure found
        Left failure -> do
          logLine ("the new rtpengine could not be checked: " ++ describe failure)
          pure (False, -1, 0, Nothing)
      if taken
        then do
          end (pid current)
          void (cli next ("ksrm " <> BC.pack (show (index (database current)))))
          flush (database current)
          logLine ("rtpengine on database " ++ show (index next) ++ " took " ++ maybe "its" show calls ++ " calls over")
          pure Current {database = next, pid = process, handled = asked, failed = False, failedAt = 0, failures = 1}
        else do
          end process
          void (setOwner (database current))
          flush next
          logLine ("the new rtpengine did not take the calls over: it has " ++ show has ++ " and has ended " ++ show gone ++ " of " ++ maybe "an unknown number" show calls ++ "; the running one goes on")
          failedOn current asked

run :: FilePath -> FilePath -> IO ()
run directory program = do
  runtime <- getEnv "RUNTIME_DIRECTORY"
  self <- ownProgram
  let requested = runtime </> "requested"
  -- When the launcher before this one was of another version, whose file
  -- this one does not read, as after an update or a return to an earlier
  -- version, the running rtpengine is found again: the one of the database
  -- that Valkey names for the calls. What it was started for is unknown, so
  -- the next request hands its calls over.
  kept <- stored (runtime </> "current.json")
  adopted <- case kept of
    Stored found -> pure (Just found)
    _ -> do
      said <- either (const Nothing) id <$> trySync owner
      found <- maybe (pure Nothing) (\on -> fmap ((,) on) <$> pidOf (runtime </> ("rtpengine-" ++ show (index on) ++ ".pid"))) said
      pure (fmap (\(on, process) -> Current {database = on, pid = process, handled = -1, failed = False, failedAt = 0, failures = 1}) found)
  running <- maybe (pure False) (alive . pid) adopted
  current <- case adopted of
    Just found | running -> pure found
    _ -> do
      -- Valkey, which systemd starts before, may not take connections yet.
      let ready :: Int -> IO ()
          ready left = do
            answer <- valkey 0 ["ping"]
            unless (answer == Just (Status "PONG")) $ if left == 0 then fail "Valkey does not answer" else threadDelay 250000 >> ready (left - 1)
      ready 40
      -- A reload for this executable, before it starts, is done with it.
      asked <- decoded requested
      -- The calls of the rtpengine that ran before: without Valkey's word,
      -- as after it lost it, those of the database that has more of them,
      -- by sizes that Valkey gave, as when a handover stopped half way.
      said <- owner
      on <- case said of
        Just found -> pure found
        Nothing -> do
          sizes <- (,) <$> saved One <*> saved Two
          case sizes of
            (Just first, Just second) -> pure (if second > first then Two else One)
            _ -> fail "Valkey does not say which of its databases has calls"
      flush (other on)
      process <- start directory program on Nothing >>= maybe (fail "rtpengine did not start") pure
      took <- setOwner on
      unless took $ end process >> fail "Valkey did not take the database that has the calls"
      let done = case asked of
            Just found | launcher found == self, executable found == program -> request found
            _ -> 0
      pure Current {database = on, pid = process, handled = done, failed = False, failedAt = 0, failures = 1}
  saveCurrent current
  loop self requested (0 :: Int) current
  where
    loop self requested tick current = do
      threadDelay 1000000
      running <- alive (pid current)
      unless running $ logLine "rtpengine exited" >> exitFailure
      -- Which database has the calls, also after Valkey lost it, as when
      -- it crashed: the next rtpengine would otherwise start on the other
      -- one and empty this one.
      when ((tick + 1) `mod` 10 == 0) $ do
        said <- trySync owner
        case said of
          Right found | found /= Just (database current) -> do
            logLine ("Valkey named database " ++ maybe "none" (show . index) found ++ " for the calls; it is " ++ show (index (database current)))
            void (setOwner (database current))
          _ -> pure ()
      asked <- decoded requested
      time <- seconds
      -- A handover that failed, as while Valkey was down, is tried again
      -- after a while, longer each time: each try takes new calls for a few
      -- seconds from the running one, which goes on until then, with its
      -- ports.
      let retry = failed current && time - failedAt current >= retryAfter (failures current)
      next <- case asked of
        Just found | request found /= handled current || retry -> do
          -- A new version of the launcher takes over, and does the reload.
          when (launcher found /= self) $ do
            saveCurrent current
            executeFile (launcher found) False ["run", directory, executable found] Nothing
          -- One that fails before it starts the new one, as when the mesh
          -- does not say the gateway's addresses, fails as the others do.
          handed <- trySync (handOver directory (executable found) current (request found))
          after <- case handed of
            Right result -> pure result
            Left failure -> do
              logLine ("the handover failed: " ++ describe failure ++ "; the running one goes on")
              failedOn current (request found)
          saveCurrent after
          pure after
        _ -> pure current
      loop self requested (tick + 1) next

-- Before rtpengine stops: its calls as they are now, for the next one.
stop :: IO ()
stop = do
  said <- trySync owner
  case said of
    Right (Just on) -> void (cli on "active")
    _ -> pure ()

-- Asks run to hand the calls over to a new rtpengine, of this launcher and
-- executable. Every version of the format has these three, by which a running
-- launcher gives way to a newer one.
reload :: FilePath -> IO ()
reload program = do
  runtime <- getEnv "RUNTIME_DIRECTORY"
  self <- ownProgram
  asked <- (floor :: Double -> Integer) . (* 1000000) . realToFrac <$> getPOSIXTime
  save (runtime </> "requested") (Request asked self program)
  -- The deployment waits for the new rtpengine, and fails with it.
  let wait :: Int -> IO ()
      wait 0 = fail "rtpengine did not take the reload in time"
      wait left = do
        current <- cached (runtime </> "current.json")
        case current of
          Just found | handled found == asked -> when (failed found) (fail "the new rtpengine did not take the calls over")
          _ -> threadDelay 250000 >> wait (left - 1)
  wait 240
