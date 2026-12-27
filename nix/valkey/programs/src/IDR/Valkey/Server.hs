-- The server unit's steps: its wait for a placement or for its role in a
-- Sentinel deployment; its configuration and users as it starts; its place
-- in a cluster and first copy of the data; reloads of users, passwords and
-- settings; the hand-over of a primary's role before it stops; and its
-- readiness, which also ends the first copy.
module IDR.Valkey.Server
  ( await,
    serve,
    joinMembers,
    reload,
    stop,
    ready,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, bracket, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Durable), optionalFile, privateFile, readOptionalFile, removeIfExists, syncPath, write)
import IDR.Common.Log (describe, logLine)
import IDR.Valkey.Cluster (clusterSettings, forgetReplaced, form, nodename, takeBack)
import IDR.Valkey.Declaration
import IDR.Valkey.Discovery
import IDR.Valkey.Kernel.Types qualified as K
import IDR.Valkey.Placement (awaitPlacement, resolve)
import IDR.Valkey.Render
import IDR.Valkey.Resp
import MAlonzo.Code.IDR.Valkey.Foreign (role)
import System.Directory (doesFileExist, renameFile)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (SeekMode (AbsoluteSeek))
import System.Posix.IO (LockRequest (WriteLock), OpenFileFlags (cloexec, nofollow), OpenMode (ReadWrite), closeFd, defaultFileFlags, openFd, waitToSetLock)
import System.Posix.Process (executeFile)
import System.Systemd.Daemon (notifyReady)
import Text.Read (readMaybe)

socket :: Declaration -> FilePath
socket d = d.paths.runtime </> "valkey.sock"

sentinelSocket :: Declaration -> FilePath
sentinelSocket d = d.paths.sentinelRuntime </> "sentinel.sock"

-- The server, as its local administrator.
local :: Declaration -> (Connection -> IO a) -> IO a
local d action = do
  password <- readLocalPassword d.paths.runtime
  with 5 (Socket (socket d)) (Login "idr-local" password) action

number :: ByteString -> Map ByteString ByteString -> Integer
number key i = fromMaybe 0 (M.lookup key i >>= readMaybe . BC.unpack)

checkLocal :: Declaration -> IO K.Found
checkLocal d = do
  found <- dataFound d
  passwords <- readPasswords d
  void (serverAcl passwords d "check" Nothing)
  void (renderDirectives d.directives)
  pure found

-- Checks the local inputs, then waits for what the other members decide:
-- the shard's placement, or the primary to follow, if any. Its first wait
-- reports the start complete. Otherwise the server does once it has loaded
-- its data.
await :: Declaration -> IO (Maybe Endpoint)
await d = do
  found <- checkLocal d
  -- The exporter starts with this unit, also while it waits.
  void (exporterLogin d d.paths.runtime)
  awaitPlacement d
  target <- case d.sentinel of
    Nothing -> pure Nothing
    Just s -> do
      -- Changed passwords reach the running Sentinel here too: a deployment
      -- that restarts the server does not reload it.
      synced <- try (readPasswords d >>= syncSentinel d)
      either (\e -> logLine ("The Sentinel keeps its passwords until it starts again: " <> describe (e :: SomeException))) pure synced
      startRole d s found
  -- Last, as from here on a reload changes the server's own files.
  void (newLocalPassword d.paths.runtime)
  pure target

serve :: Maybe Endpoint -> Declaration -> IO ()
serve target declared = do
  d <- resolve declared
  found <- dataFound d
  passwords <- readPasswords d
  password <- readLocalPassword d.paths.runtime
  metrics <- exporterLogin d d.paths.runtime
  writePrivate (d.paths.runtime </> "users.acl") =<< serverAcl passwords d password metrics
  -- Before the configuration: a secret that changes meanwhile is set again
  -- at the reload that follows.
  writeApplied d =<< liveSettings d
  replication <-
    if null d.members
      then pure ""
      else do
        auth <- firstPassword passwords d.members
        pure (line ["primaryuser", "idr"] <> line ["primaryauth", quote auth])
  settings <- renderDirectives d.directives
  following <- case d.sentinel of
    Nothing -> pure ""
    Just _ -> do
      -- A replica without data takes no part in a failover until it holds
      -- its primary's: Sentinel would promote it, empty, should the primary
      -- be down a moment. `ready` restores the priority.
      host <- ownHost d
      if isJust target && found == K.Empty
        then do
          marker <- privateFile (firstCopyPath d)
          write Durable (Just 0o600) marker ""
          holds <- snapshotHolds d
          if holds
            then do
              -- With an append-only file, Valkey does not load this copy, and
              -- saves an empty snapshot over it as it stops. It is the last
              -- copy if the primary loses its data now.
              logLine ("Keeping the copy of an interrupted synchronization as " <> receivedPath d <> " until the next one is complete")
              renameFile (snapshotPath d) (receivedPath d)
            else
              -- A diskless load does not replace an empty snapshot, which
              -- must not outlive the marker.
              removeIfExists (snapshotPath d)
        else removeIfExists (firstCopyPath d)
      pure $
        line ["replica-announce-ip", host] <> case target of
          Nothing -> ""
          Just e ->
            line ["replicaof", quote e.address, quote (BC.pack (show e.port))]
              <> (if found == K.Empty then line ["replica-priority", "0"] else "")
  node <- maybe (pure "") (clusterSettings d) d.cluster
  let file = d.paths.runtime </> "valkey.conf"
  writePrivate file $
    BS.concat
      [ "# Written by idr-valkey at every start of the server.\n",
        settings,
        line ["daemonize", "no"],
        line ["supervised", "systemd"],
        line ["dir", quote (BC.pack d.paths.state)],
        line ["unixsocket", quote (BC.pack (socket d))],
        line ["aclfile", quote (BC.pack (d.paths.runtime </> "users.acl"))],
        replication,
        following,
        node
      ]
  executeFile d.server False [file] Nothing

-- The primary that the server follows, if any, once the Sentinels' answer
-- decides it. A server that waits does not run, so that the Sentinels see
-- it down and fail over to a replica.
startRole :: Declaration -> Sentinel -> K.Found -> IO (Maybe Endpoint)
startRole d s found = do
  own <- ownHost d
  let decide :: Int -> IO (Maybe Endpoint)
      decide n = do
        initial <- founder d s own
        here <- askSentinel (Socket (sentinelSocket d))
        others <- answers d s
        let heard = maybe others (: others) here
            answer = best heard
            named = classify own answer
            votes a = length [() | b <- heard, b.primary == a.primary, b.epoch == a.epoch]
            -- A fresh local Sentinel can still name this member after disk
            -- loss. Silence from another voter never confirms a new store.
            confirmed a
              | named == K.Me False && found == K.Empty =
                  initial && a.epoch == 0 && votes a == s.voters && not (any (.replicas) heard)
              | otherwise = votes a >= max s.quorum (s.voters `div` 2 + 1)
            agreed = maybe False confirmed answer
        case role agreed named found of
          _ | any (.failover) heard -> wait n "Waiting for the Sentinels' failover to end"
          _ | not agreed -> wait n "Waiting for the Sentinels to agree on a primary"
          K.Primary -> pure Nothing
          K.Replica -> pure ((.primary) <$> answer)
          K.WaitForFailover -> wait n "Waiting for the Sentinels to fail over from this member, which lost its data"
      wait n message = do
        when (n == 0) (void notifyReady)
        when (n `mod` 15 == 0) (logLine message)
        threadDelay 2000000
        decide (n + 1)
  decide 0

-- Runs beside the server, which may still wait or load its data.
joinMembers :: Declaration -> IO ()
joinMembers declared = do
  loaded
  d <- resolve declared
  local d $ \c -> forM_ d.cluster $ \cl -> do
    form d cl c
    forgetReplaced d c
    when cl.primary (takeBack d cl c 60)
  where
    loaded = do
      result <- try (local declared (\c -> info c ["persistence"]))
      let serving = either (\(_ :: SomeException) -> False) ((/= Just "1") . M.lookup "loading") result
      unless serving $ threadDelay 1000000 >> loaded

-- A copy that Valkey received and did not finish loading.
receivedPath :: Declaration -> FilePath
receivedPath d = snapshotPath d <> ".received"

-- Whether the server's replication and persistence show a complete copy.
copied :: Declaration -> Map ByteString ByteString -> Bool
copied d i = received && (not d.persistence.appendonly || saved)
  where
    has key value = M.lookup key i == Just value
    -- Also once the primary is lost, whose place this member may have to take:
    -- without a copy, or while it loads one, Valkey gives the offset 1.
    received = has "role" "slave" && has "master_sync_in_progress" "0" && (has "master_link_status" "up" || number "slave_repl_offset" i > 1)
    -- Valkey may still be rewriting the append-only file after link-up.
    saved = has "aof_enabled" "1" && has "aof_rewrite_in_progress" "0" && has "aof_rewrite_scheduled" "0" && has "aof_last_bgrewrite_status" "ok"

endFirstCopy :: Declaration -> Connection -> IO ()
endFirstCopy d c = withPriorityLock d $ do
  settings <- readApplied d >>= maybe (fail "Missing Valkey settings at first sync") pure
  -- Of a repeated directive, Valkey takes the last line.
  let priority = maybe "100" (snd . BC.breakEnd (== ' ') . snd) (find (isPriority . fst) (reverse settings))
  void (command_ 10 c ["CONFIG", "SET", "replica-priority", priority])
  removeIfExists (receivedPath d)
  removeIfExists (firstCopyPath d)
  syncPath d.paths.state

isPriority :: ByteString -> Bool
isPriority name = name `elem` ["replica-priority", "slave-priority"]

-- A reload during the copy records the new priority for its end. Serialize
-- that update with restoring the priority and removing the marker.
withPriorityLock :: Declaration -> IO a -> IO a
withPriorityLock d action
  | Nothing <- d.sentinel = action
  | otherwise = bracket (optionalFile open) (mapM_ closeFd) $ \marker -> do
      forM_ marker $ \fd -> waitToSetLock fd (WriteLock, AbsoluteSeek, 0, 0)
      action
  where
    open = openFd (firstCopyPath d) ReadWrite defaultFileFlags {cloexec = True, nofollow = True}

-- Users, passwords and settings apply live: the ACL files again, with the
-- same local administrators, the members' password where it is in use, and
-- in one CONFIG SET the settings that changed since the server took them.
-- The module restarts the server for the others.
reload :: Declaration -> IO ()
reload d | arbiter d = readPasswords d >>= syncSentinel d
reload d =
  prepared d.paths.runtime >>= \case
    True -> resolve d >>= reloadServer
    -- A server that has yet to start reads its inputs then.
    False -> do
      void (checkLocal d)
      forM_ d.sentinel (\_ -> readPasswords d >>= syncSentinel d)

reloadServer :: Declaration -> IO ()
reloadServer d = withPriorityLock d $ do
  passwords <- readPasswords d
  password <- readLocalPassword d.paths.runtime
  metrics <- exporterLogin d d.paths.runtime
  writePrivate (d.paths.runtime </> "users.acl") =<< serverAcl passwords d password metrics
  settings <- liveSettings d
  applied <- fromMaybe [] <$> readApplied d
  copying <- firstCopyPending d
  -- Setting the same path again makes Valkey read the file again.
  let files = [TE.encodeUtf8 x.name | x <- d.directives, not (null [() | Path _ <- x.arguments])]
      changed = [setting | setting@(name, value) <- settings, lookup name applied /= Just value || name `elem` files, not (copying && isPriority name)]
  local d $ \c -> do
    void (command_ 10 c ["ACL", "LOAD"])
    unless (null changed) $ do
      logLine ("Setting " <> unwords (map (BC.unpack . fst) changed))
      void (command_ 10 c ("CONFIG" : "SET" : concatMap (\(name, value) -> [name, value]) changed))
    unless (null d.members) $ do
      auth <- firstPassword passwords d.members
      void (command_ 10 c ["CONFIG", "SET", "primaryauth", auth])
    forM_ d.cluster $ \cl -> do
      void (command_ 10 c ["CONFIG", "SET", "cluster-announce-human-nodename", nodename cl])
      when cl.primary (takeBack d cl c 1)
  writeApplied d settings
  forM_ d.sentinel (\_ -> syncSentinel d passwords)

-- The live settings, including the priority deferred until the first sync.
appliedPath :: Declaration -> FilePath
appliedPath d = d.paths.runtime </> "settings"

readApplied :: Declaration -> IO (Maybe [(ByteString, ByteString)])
readApplied d = (>>= readMaybe . BC.unpack) <$> readOptionalFile (appliedPath d)

writeApplied :: Declaration -> [(ByteString, ByteString)] -> IO ()
writeApplied d = writePrivate (appliedPath d) . BC.pack . show

-- The running Sentinel's users, and its passwords at the members and at
-- the other Sentinels. A Sentinel that is not running takes them at its
-- start.
syncSentinel :: Declaration -> Passwords -> IO ()
syncSentinel d passwords = do
  running <- doesFileExist (sentinelSocket d)
  when running $ do
    sentinelPassword <- readLocalPassword d.paths.sentinelRuntime
    metrics <- exporterLogin d d.paths.sentinelRuntime
    writePrivate (sentinelAclPath d) =<< sentinelAcl passwords d sentinelPassword metrics
    auth <- firstPassword passwords d.members
    with 5 (Socket (sentinelSocket d)) (Login "idr-local" sentinelPassword) $ \c -> do
      void (command_ 10 c ["ACL", "LOAD"])
      void (command_ 10 c ["SENTINEL", "SET", "valkey", "auth-pass", auth])
      void (command_ 10 c ["SENTINEL", "CONFIG", "SET", "sentinel-pass", auth])

-- Before systemd stops the server, which saves its data: a primary with a
-- replica hands its role over, as the Sentinels agree it, so that no
-- acknowledged write is lost.
stop :: Declaration -> IO ()
stop d = do
  result <- try $ do
    local d $ \c -> do
      -- Valkey refuses to stop while it writes its first append-only file.
      let rewritten :: Int -> IO ()
          rewritten n = do
            i <- info c ["persistence"]
            when (n > 0 && any (\k -> M.lookup k i == Just "1") ["aof_rewrite_in_progress", "aof_rewrite_scheduled"]) $
              threadDelay 1000000 >> rewritten (n - 1)
      rewritten 30
    forM_ d.sentinel (handOver d)
  either (\e -> logLine ("Stopping without a hand-over: " <> describe e)) pure (result :: Either SomeException ())

handOver :: Declaration -> Sentinel -> IO ()
handOver d s = do
  i <- local d (\c -> info c ["replication"])
  when (M.lookup "role" i == Just "master" && number "connected_slaves" i > 0) $ do
    passwords <- readPasswords d
    auth <- firstPassword passwords d.members
    own <- ownHost d
    others <- otherMembers d
    let targets = Socket (sentinelSocket d) : map (\a -> Tcp (show a) s.port) others
        ask [] = pure Nothing
        ask (t : rest) = do
          r <- try (with 5 t (Login "idr" auth) (\sc -> command 10 sc ["SENTINEL", "FAILOVER", "valkey", "COORDINATED"]))
          either (\(_ :: SomeException) -> ask rest) (pure . Just . (t,)) r
    answer <- ask targets
    case answer of
      Just (t, SingleLine _) -> handedOver t own 60
      Just (t, Error e) | "INPROG" `BS.isPrefixOf` e -> handedOver t own 60
      Just (_, r) -> logLine ("No hand-over: " <> describeReply r)
      Nothing -> logLine "No hand-over: no Sentinel answered"
  where
    -- Until the server follows another member and the Sentinel that leads
    -- the failover ends it. Until then, that Sentinel still names this
    -- member, which would start again as the primary, and a Sentinel that
    -- stops with the server would leave the others without the new primary.
    handedOver :: Target -> ByteString -> Int -> IO ()
    handedOver _ _ 0 = logLine "The hand-over did not finish in time"
    handedOver t own n = do
      named <- askSentinel t
      -- Sentinel disconnects normal clients at the change of role.
      following <- case named of
        Just a
          | not a.failover && a.primary.address /= own ->
              local d (\c -> (== Just "slave") . M.lookup "role" <$> info c ["replication"])
        _ -> pure False
      if following
        then logLine "Handed the primary's role over"
        else threadDelay 1000000 >> handedOver t own (n - 1)

-- The mesh's readiness: the server answers and has loaded its data, a
-- replica follows its primary and may replace it, the Sentinel beside it
-- answers, and the cluster is ok; an arbiter's Sentinel answers. With a
-- published port, the server's unit waits for this before it has started,
-- so the step that ends the first copy cannot be in a unit after it.
ready :: Declaration -> IO ()
ready d = do
  -- The unit logs what it waits for.
  waits <- not <$> prepared (if arbiter d then d.paths.sentinelRuntime else d.paths.runtime)
  when waits $ exitWith (ExitFailure 1)
  if arbiter d then sentinelReady d else serverReady d

sentinelReady :: Declaration -> IO ()
sentinelReady d = do
  result <- try (with 2 (Socket (sentinelSocket d)) NoLogin $ \c -> void (command_ 2 c ["PING"]))
  either (\e -> logLine ("Not ready: the Sentinel is not answering: " <> describe (e :: SomeException)) >> exitWith (ExitFailure 1)) pure result

serverReady :: Declaration -> IO ()
serverReady d = do
  result <- try $ do
    let clustered = isJust d.cluster || isJust d.automatic
    (i, state, excluded) <- local d $ \c -> do
      i <- info c ["persistence", "replication"]
      pending <- firstCopyPending d
      let done = pending && copied d i
      when done (endFirstCopy d c)
      state <- if clustered then Just <$> report c ["CLUSTER", "INFO"] else pure Nothing
      pure (i, state, pending && not done)
    forM_ d.sentinel $ \_ -> with 2 (Socket (sentinelSocket d)) NoLogin $ \c -> void (command_ 2 c ["PING"])
    pure $
      ["loading its data" | M.lookup "loading" i == Just "1"]
        ++ [ "not in sync with its primary"
           | M.lookup "role" i == Just "slave",
             M.lookup "master_link_status" i /= Just "up" || M.lookup "master_sync_in_progress" i == Just "1"
           ]
        ++ ["not yet taking part in failovers" | excluded]
        ++ ["in a cluster that is not ok" | Just s <- [state], M.lookup "cluster_state" s /= Just "ok"]
  let problems = either (\e -> ["not answering: " <> describe (e :: SomeException)]) id result
  unless (null problems) $ do
    logLine ("Not ready: " <> unwords problems)
    exitWith (ExitFailure 1)

-- Whether this member runs the Sentinel alone.
arbiter :: Declaration -> Bool
arbiter d = maybe False (.arbiter) d.sentinel
