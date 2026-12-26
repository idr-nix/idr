-- Only the holder of the current declaration's lease publishes key IDs.
-- A deployment can stage the new file hours before a long call drains,
-- so acceptance comes from the running servers themselves.
module IDR.LiveKit.Activation (activate) where

import Control.Concurrent (newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), handOff, private, privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Proposal (..), Revision, Stored (..), thisVersion)
import IDR.Common.Process (tryChild)
import IDR.LiveKit.Keys (SigningKey (issuer), probeToken, readKeys)
import MAlonzo.Code.IDR.LiveKit.Foreign qualified as Kernel
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (status200, status401)
import System.CPUTime (getCPUTime)
import System.Environment (getEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((<.>), (</>))
import System.INotify (EventVariety (Delete, MoveIn, MoveOut), addWatch, withINotify)
import System.Timeout (timeout)

data Settings = Settings
  { expected :: Int,
    port :: Int,
    host :: Text,
    service :: String,
    sharedDirectory :: FilePath,
    lease :: FilePath,
    check :: [String],
    metrics :: Maybe FilePath,
    clientRetention :: Int
  }

instance FromJSON Settings where
  parseJSON = withObject "LiveKit activation" $ \o -> do
    thisVersion o
    Settings
      <$> o .: "expected"
      <*> o .: "port"
      <*> o .: "host"
      <*> o .: "id"
      <*> o .: "sharedDirectory"
      <*> o .: "lease"
      <*> o .: "check"
      <*> o .: "metrics"
      <*> o .: "clientRetention"

type Issuers = Map Text Text

-- A missing file permits a proposal only if the key is still absent in
-- etcd. A damaged value's revision is unknown and cannot be replaced.
active :: Settings -> IO (Maybe Revision, Issuers)
active s = do
  let parse = withObject "LiveKit active keys" $ \o -> thisVersion o >> o .: "keys"
  found <- readOptionalFile ("/run/idr-mesh/shared" </> s.service </> "livekit-keys.json")
  case found of
    Nothing -> pure (Nothing, Map.empty)
    Just raw
      | Just (Stored rev value) <- decodeStrict' raw,
        Just keys <- parseMaybe parse value ->
          pure (Just rev, keys)
      | otherwise -> fail "Invalid LiveKit activation in shared values"

-- The declaration's timestamp survives restarts of the verifier and
-- follows the rollout to a new lease holder.
entitled :: Settings -> IO (Maybe Integer)
entitled s = do
  now <- getPOSIXTime
  let leaseHeld = withObject "lease" $ \o -> do
        thisVersion o
        held <- o .: "held"
        untilAt <- o .: "until"
        pure (held && fromIntegral (untilAt :: Integer) > now)
  raw <- readOptionalFile s.lease
  case s.check of
    exe : args
      | Just True <- raw >>= decodeStrict' >>= parseMaybe leaseHeld -> do
          (code, output, _) <- tryChild exe (args ++ ["--json"]) ""
          let generation = withObject "declaration" $ \o -> thisVersion o >> o .: "generation"
          pure $ if code == ExitSuccess then decodeStrict' (BS.pack output) >>= parseMaybe generation else Nothing
    _ -> pure Nothing

-- An instance's own peer file lists the remote members only. Require
-- the exact expected count, including the one answering locally. Wait
-- out a drain rather than omitting the instance from the vote.
members :: Settings -> IO [Text]
members s = do
  let member = withObject "server" $ \o -> do
        registered <- o .:? "registered" .!= True
        state <- o .: "state"
        unless (registered && state == ("ready" :: Text)) $ fail "Server unavailable"
        o .: "address"
      parse :: Value -> Parser [Text]
      parse = withObject "servers" $ \o -> thisVersion o >> (o .: "members" >>= mapM member)
  raw <- readOptionalFile ("/run/idr-mesh/peers" </> s.service <.> "json")
  let found = case raw of
        Nothing | s.expected == 1 -> Just []
        _ -> raw >>= decodeStrict' >>= parseMaybe parse
  case found of
    Just others
      | let hosts = s.host : others,
        length hosts == s.expected,
        Set.size (Set.fromList hosts) == s.expected ->
          pure hosts
    _ -> pure []

-- An HTTP error may contain the entire request including the token.
-- Never log it, redirect it or send the probe through a forward proxy.
accepts :: Http.Manager -> IORef Int -> Int -> SigningKey -> Text -> IO Bool
accepts manager count port k host = do
  atomicModifyIORef' count (\n -> (n + 1, ()))
  result <- trySync $ do
    token <- probeToken k
    let target = if ":" `T.isInfixOf` host then "[" <> host <> "]" else host
    req <- Http.parseRequest ("http://" <> T.unpack target <> ":" <> show port <> "/twirp/livekit.RoomService/ListRooms")
    let query =
          req
            { Http.method = "POST",
              Http.requestHeaders = [("Authorization", "Bearer " <> token), ("Content-Type", "application/json")],
              Http.requestBody = Http.RequestBodyBS "{\"names\":[\"idr-livekit-key-probe\"]}",
              Http.redirectCount = 0
            }
    response <- Http.httpNoBody query manager
    pure (Http.responseStatus response)
  case result of
    Right status | status == status200 -> pure True
    Right status | status == status401 -> pure False
    _ -> fail ("LiveKit API probe failed on " ++ T.unpack host)

-- Stop on the first incomplete batch. A replica still running the
-- previous version can otherwise cause a failed login per client.
accepted :: Http.Manager -> IORef Int -> Settings -> [Text] -> [SigningKey] -> IO Bool
accepted manager count s hosts = each
  where
    each [] = pure True
    each (k : ks) = do
      answers <- batch (accepts manager count s.port k) hosts
      if Kernel.complete (toInteger s.expected) answers then each ks else pure False
    batch _ [] = pure []
    batch probe pending = do
      let (group, rest) = splitAt 4 pending
      answers <- mapConcurrently probe group
      if and answers then (answers ++) <$> batch probe rest else pure answers

publish :: Settings -> Maybe Revision -> Issuers -> IO ()
publish s revision issuers = do
  let payload = object ["version" .= (1 :: Int), "keys" .= issuers]
      output = s.sharedDirectory </> "proposals/livekit-keys.json"
  drafts <- private "/var/lib/idr-mesh/drafts"
  handOff drafts 0o644 output (BL.toStrict (encode (Proposal revision payload)))

data Phase = Settled | Waiting | Incomplete | Previous | Failed | Proposed
  deriving (Eq, Show)

attempt :: Http.Manager -> IORef Int -> Settings -> Map Text SigningKey -> Maybe Revision -> Issuers -> Integer -> IO Phase
attempt manager count s desired revision published generation =
  members s >>= \case
    [] -> pure Incomplete
    hosts -> do
      let changed = Map.filterWithKey (\name k -> Map.lookup name published /= Just k.issuer) desired
      ok <- accepted manager count s hosts (Map.elems changed)
      if not ok
        then pure Previous
        else do
          -- The membership or the authority to activate these credentials
          -- can change while the checks are in flight.
          latest <- members s
          authority <- entitled s
          if latest == hosts && authority == Just generation
            then Proposed <$ publish s revision (Map.map issuer desired)
            else pure Incomplete

data Stats = Stats {checks :: Int, failures :: Int, elapsed :: Double}

report :: Settings -> Stats -> Int -> Map Text Integer -> IO ()
report s totals probes clients = forM_ s.metrics $ \file -> do
  cpu <- getCPUTime
  let metric key value = "idr_livekit_" <> key <> " " <> show value
      series (name, since) =
        let label = "{client=\"" <> T.unpack name <> "\"}"
         in [ metric ("rotation_pending" <> label) (fromEnum (since /= 0)),
              metric ("rotation_started_timestamp_seconds" <> label) since,
              metric ("rotation_retention_seconds" <> label) s.clientRetention
            ]
      lines' =
        [ metric "activation_checks_total" totals.checks,
          metric "activation_failures_total" totals.failures,
          metric "activation_seconds_total" totals.elapsed,
          metric "activation_cpu_seconds_total" (fromIntegral cpu / 1e12 :: Double),
          metric "activation_probes_total" probes
        ]
          ++ concatMap series (Map.toList clients)
  path <- privateFile file
  write Atomic (Just 0o644) path (BS.pack (unlines lines'))

activate :: FilePath -> IO ()
activate file = withINotify $ \notify -> do
  s <- either fail pure =<< eitherDecodeFileStrict' file
  credentials <- getEnv "CREDENTIALS_DIRECTORY"
  desired <- readKeys (credentials </> "current")
  manager <- Http.newManager (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings) {Http.managerResponseTimeout = Http.responseTimeoutMicro 2000000}
  probes <- newIORef 0
  changed <- newEmptyMVar
  -- Retry a rejected key as soon as a peer's readiness changes. While
  -- the old server drains there is no need for repeated failed logins.
  _ <- addWatch notify [MoveIn, MoveOut, Delete] "/run/idr-mesh/peers" (\_ -> void (tryPutMVar changed ()))
  let target = Map.map issuer desired
      wait Settled = threadDelay 60000000
      wait Proposed = threadDelay 2000000
      wait Waiting = threadDelay 2000000
      wait _ = void (timeout 30000000 (takeMVar changed))
      loop totals previous started = do
        begin <- getMonotonicTime
        now <- floor <$> getPOSIXTime
        let pending published since name keyId
              | Map.lookup name published == Just keyId = 0
              | Just at <- Map.lookup name started, at /= 0 = min at since
              | otherwise = since
        result <- trySync $ do
          (rev, published) <- active s
          authority <- if published == target then pure Nothing else entitled s
          phase <- case authority of
            Just generation -> attempt manager probes s desired rev published generation
            Nothing -> pure (if published == target then Settled else Waiting)
          pure (phase, Map.mapWithKey (pending published (fromMaybe now authority)) target)
        end <- getMonotonicTime
        let (state, next, message) = case result of
              Left err -> (Failed, started, describe err)
              Right (phase, values) -> (phase, values, show phase)
            updated = Stats (totals.checks + 1) (totals.failures + fromEnum (state == Failed)) (totals.elapsed + end - begin)
        when (Just message /= previous) (logLine ("LiveKit signing key activation: " <> message))
        written <- trySync (readIORef probes >>= \n -> report s updated n next)
        forM_ (either Just (const Nothing) written) $ \e -> logLine ("LiveKit metrics: " <> describe e)
        wait state
        loop updated (Just message) next
  loop (Stats 0 0 0) Nothing Map.empty
