-- What the gateway does now, and the room that it keeps for its records.
module IDR.Sip.Supervisor.Status
  ( Kept (..),
    Left' (..),
    keepFree,
    recordsDeletedAt,
    writeStatus,
    recoveryHeartbeat,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (foldM, forM, forever, when)
import Data.Aeson (Value, object, (.=))
import Data.Bits ((.&.))
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit)
import Data.List (isPrefixOf, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock (getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import IDR.Common.File (readOptionalFile, removeIfExists)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Sip.Network (Network (..), Public (..))
import IDR.Sip.Stored (cached, formatVersion)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Config
import IDR.Sip.Supervisor.Gateway
import IDR.Sip.Supervisor.Generations
import IDR.Sip.Supervisor.Lookup
import IDR.Sip.Supervisor.Rpc
import IDR.Sip.Valkey qualified as Valkey
import System.Directory (doesPathExist, listDirectory, removeDirectory, removeFile)
import System.DiskSpace (DiskUsage (..), getDiskUsage)
import System.FilePath (makeRelative, splitDirectories, takeDirectory, takeFileName, (</>))
import System.Posix.Files (fileSize, getSymbolicLinkStatus, isDirectory, isRegularFile, modificationTimeHiRes)
import Text.Read (readMaybe)

-- A complete file of the records.
data Record = Record {kind :: Kind, name :: FilePath, size :: Integer, modified :: Double}

-- What is left of a kind of records: its size, its files, and how long the
-- oldest has waited since it was complete.
data Left' = Left' {leftKind :: Text, leftUpload :: Bool, bytes :: Integer, files :: Int, oldest :: Integer}

-- What is left of each kind, how many records went, and when records last
-- went, if any did.
data Kept = Kept {kinds' :: [Left'], deleted :: Integer, deletedAt :: Maybe Integer}

-- When the gateway last deleted records to keep keepFree free, or 0.
recordsDeletedAt :: Paths -> IO Integer
recordsDeletedAt at' = do
  written <- either (const Nothing) id <$> trySync (readOptionalFile (state at' </> "records-deleted"))
  pure (fromMaybe 0 (written >>= readMaybe . trim . BC.unpack))

below :: FilePath -> IO [(FilePath, Integer, Double)]
below directory' = do
  names <- either (const []) id <$> trySync (listDirectory directory')
  fmap concat . forM names $ \entry -> do
    let file = directory' </> entry
    found <- trySync (getSymbolicLinkStatus file)
    case found of
      Right status
        | isDirectory status -> below file
        | isRegularFile status -> pure [(file, fromIntegral (fileSize status), realToFrac (modificationTimeHiRes status))]
      _ -> pure []

-- The complete files of the records, oldest first: unchanged for their
-- kind's minAge, but recordings that the daemon has not finished.
recordFiles :: Records -> IO [Record]
recordFiles of' = do
  time <- realToFrac <$> getPOSIXTime :: IO Double
  found <- forM (kinds of') $ \kind' -> do
    listed <- below (kindDirectory kind')
    pure
      [ Record kind' file bytes' changed
      | (file, bytes', changed) <- listed,
        take 1 (splitDirectories (makeRelative (kindDirectory kind') file)) `notElem` [[".partial"], [".unrepaired"]],
        time - changed >= fromIntegral (minAge kind')
      ]
  pure (sortOn modified (concat found))

-- Keeps keepFree percent of the state directory's filesystem free, as df
-- counts it, without the blocks that only root may use: below it, the oldest
-- complete records go, also those that the upload did not take yet, as while
-- its remote is down or none is set. Only those that waited two minutes more
-- than their kind's minAge, so that a working upload takes them first.
keepFree :: Paths -> Records -> IO Kept
keepFree at' of' = do
  found <- recordFiles of'
  time <- realToFrac <$> getPOSIXTime :: IO Double
  let candidates = [record | record <- found, time - modified record >= fromIntegral (minAge (kind record)) + 120]
  gone <-
    if keepFree' <= 0 || null candidates
      then pure 0
      else do
        usage <- trySync (getDiskUsage (state at'))
        case usage of
          Right space -> do
            let used = diskTotal space - diskFree space
                available = diskAvail space
            snd <$> foldM remove ((used + available) * keepFree' `div` 100 - available, 0) candidates
          Left _ -> pure 0
  now' <- seconds
  -- When records last went, in the state directory: the metric keeps it
  -- also through a restart before Prometheus saw it.
  when (gone > 0) $ do
    let file = state at' </> "records-deleted"
    written <- trySync (saveText file (BC.pack (show now')))
    either (\failure -> logLine (file ++ " could not be written: " ++ describe failure)) pure written
  left <- if gone > 0 then recordFiles of' else pure found
  pure
    Kept
      { deletedAt = if gone > 0 then Just now' else Nothing,
        deleted = gone,
        kinds' =
          [ Left' (kindName kind') (upload kind') (sum (map size own)) (length own) waited
          | kind' <- kinds of',
            let own = [record | record <- left, kindName (kind record) == kindName kind']
                waited = case own of
                  first' : _ -> max 0 (now' - floor (modified first') - minAge kind')
                  [] -> 0
          ]
      }
  where
    keepFree' = keepFreePercent of'
    remove (missing, count) record
      | missing <= 0 = pure (missing, count)
      | otherwise = do
          logLine ("the gateway's filesystem has less than " ++ show keepFree' ++ "% free: " ++ name record ++ " goes")
          removed <- trySync (removeFile (name record))
          present <- doesPathExist (name record)
          -- The blocks that it took, also of one that the upload took in
          -- the meantime.
          let freed = (size record + 4095) `div` 4096 * 4096
          case removed of
            Right () -> do
              -- Its directories, once empty, as those of a recording's
              -- call.
              prune (kindDirectory (kind record)) (takeDirectory (name record))
              pure (missing - freed, count + 1)
            Left failure
              | present -> logLine (name record ++ " could not go: " ++ describe failure) >> pure (missing, count)
              | otherwise -> pure (missing - freed, count)
    prune root parent = when (parent /= root && (root ++ "/") `isPrefixOf` parent) $ do
      emptied <- trySync (removeDirectory parent)
      either (const (pure ())) (const (prune root (takeDirectory parent))) emptied

-- Refresh independently of collecting per-call and per-application metrics.
-- The mesh elector checks the age too, so a stalled supervisor loses the
-- lease even if its last probe succeeded.
recoveryHeartbeat :: Paths -> Text -> IO ()
recoveryHeartbeat paths' service = forever $ do
  media <- rpc paths' ["rtpengine.ping", "all"]
  store <- Valkey.valkey 0 ["GET", "idr-sip:gateway"]
  let ready = runtime paths' </> "ready"
      storeUp = (store >>= Valkey.text) == Just (TE.encodeUtf8 service)
      mediaUp = succeeded media && "status: success" `elem` map T.strip (T.lines (output media))
  if mediaUp && storeUp then saveText ready "ready\n" else removeIfExists ready
  threadDelay 3000000

-- What the gateway does now: status.json for people and metrics.prom for
-- Prometheus, in the runtime directory.
writeStatus :: Context -> Health -> Integer -> [Generation] -> Kept -> IO ()
writeStatus context _ started generations records' = do
  let paths' = at context
      net = network context
  gateway <- settings (directory context)
  now' <- seconds
  version <- rpc paths' ["core.version"]
  let up = succeeded version
      -- A current generation that does not answer in time is asked nothing
      -- more, which would each wait.
      quiet = code version == 124
      ask = rpcUnless quiet paths'
  -- Instances as the dispatcher sees them: active or not.
  listed <- output <$> ask ["dispatcher.list"]
  let states = Map.fromList [(T.takeWhile (not . space) found, T.takeWhile (not . space) flags) | found <- after "URI: " listed, flags <- take 1 (after "FLAGS: " found)]
      space = (`elem` (" \n\t\r" :: String))
  applications <- forM (Map.toList (apps gateway)) $ \(named, app) -> do
    found <- instances named app
    described <- forM found $ \instance' -> do
      calls <- fromMaybe 0 . rpcNumber <$> ask ["dlg.profile_get_size", "calls", uri instance']
      -- Active, or in a probe that has not failed yet: it takes calls.
      let healthy = maybe False (\flags -> "A" `T.isPrefixOf` flags || "T" `T.isPrefixOf` flags) (Map.lookup (uri instance') states)
      pure (address instance', weight instance', healthy, calls)
    pure (named, described)
  registered <- fromMaybe Map.empty <$> cached (runtime paths' </> "registered.json") :: IO (Map Text Text)
  registrations' <- forM (Map.toList (registrations gateway)) $ \(named, account) -> do
    registered' <- registeredUser paths' (recovery gateway) named
    held <- holds named
    flags <- if held then (`rpcValue` "flags") <$> ask ["uac.reg_info", "l_uuid", "s:" <> registered'] else pure Nothing
    pure
      ( user account <> "@" <> domain account,
        -- Where, so that accounts of one user at several registrars differ.
        host account <> maybe "" ((":" <>) . shown) (port account) <> "/" <> transport account,
        held,
        -- Kamailio's flag of a registration that the registrar accepted.
        maybe False (\found -> found .&. 4 /= 0) flags,
        Map.lookup registered' registered
      )
  -- The servers of trunks that the current generation checks, and whether
  -- they answer.
  down <- map entryName . htableEntries <$> ask ["htable.dump", "down"]
  servers <- htableEntries <$> ask ["htable.dump", "servers"]
  let checked =
        [ (trunkApp trunk, trunkName trunk, [(server, (T.toLower (trunkHost trunk) <> "|" <> server) `notElem` down) | server <- T.words (fromMaybe "" (lookup named [(entryName entry, entryValue entry) | entry <- servers]))])
        | (named, trunk) <- Map.toList (trunks gateway),
          checks trunk
        ]
  stats <- output <$> ask ["htable.stats"]
  -- The entries of the table of banned addresses, named ban alone.
  let bans = fromMaybe 0 (listToMaybe [count | table <- after "name: ban" stats, T.take 1 table `elem` [" ", "\n", "\t"], found <- take 1 (after "all: " table), Just count <- [readMaybe (T.unpack (T.takeWhile isDigit found)) :: Maybe Integer]])
  transactions <- ask ["tm.stats"]
  dialogs <- fromMaybe 0 . (`rpcValue` "all") <$> ask ["dlg.stats_active"]
  -- Kamailio generations here: the current one, and those that drain.
  kamailio <- forM generations $ \generation -> do
    -- Its shared memory, which it fails calls without once none is left,
    -- without exiting: with what its allocator lost to fragments. One that
    -- does not answer in time is asked nothing more, which would each wait.
    memory <- if quiet && isCurrent generation then pure version else rpcAt paths' (slot generation) ["core.shmmem"]
    let answers = code memory /= 124
    calls <- if answers then Just . fromMaybe 0 . (`rpcValue` "all") <$> rpcAt paths' (slot generation) ["dlg.stats_active"] else pure Nothing
    connections <- if answers then publicConnections context (slot generation) else pure Nothing
    pure (generation, calls, connections, rpcValue memory "total", rpcValue memory "real_used", succeeded memory)
  time <- getCurrentTime
  let stateName generation = case phase generation of
        Current -> "current" :: Text
        Draining -> "draining"
        Stopping _ -> "stopping"
      status =
        object
          [ "version" .= formatVersion,
            "time" .= iso8601Show time,
            "kamailio"
              .= object
                [ "up" .= up,
                  "since" .= started,
                  "generations"
                    .= [ object
                           [ "slot" .= slot generation,
                             "pid" .= toInteger (pid generation),
                             "state" .= stateName generation,
                             "since" .= since generation,
                             "calls" .= calls,
                             "publicConnections" .= connections,
                             "sharedMemory" .= object ["total" .= total, "used" .= used],
                             "answers" .= answers
                           ]
                       | (generation, calls, connections, total, used, answers) <- kamailio
                       ]
                ],
            "addresses" .= object ["ipv4" .= public4 (public net), "ipv6" .= public6 (public net)],
            "calls" .= dialogs,
            "applications" .= [object ["id" .= named, "instances" .= [object ["address" .= at', "weight" .= share, "healthy" .= healthy, "calls" .= calls] | (at', share, healthy, calls) <- described]] | (named, described) <- applications],
            "registrations" .= [object ["account" .= account, "registrar" .= to, "held" .= held, "registered" .= accepted, "contact" .= contact] | (account, to, held, accepted, contact) <- registrations'],
            "trunks" .= [object ["application" .= app, "trunk" .= named, "servers" .= [object ["uri" .= server, "up" .= answers] | (server, answers) <- found]] | (app, named, found) <- checked],
            "bannedAddresses" .= bans
          ] ::
          Value
  save (runtime paths' </> "status.json") status
  let label value = T.replace "\"" "\\\"" (T.replace "\\" "\\\\" value)
      bool flag = if flag then "1" else "0" :: Text
      gauge named help values = ["# HELP " <> named <> " " <> help, "# TYPE " <> named <> " gauge"] ++ values
      counter named help values = ["# HELP " <> named <> " " <> help, "# TYPE " <> named <> " counter"] ++ values
      of' generation = "{slot=\"" <> shown (slot generation) <> "\",state=\"" <> stateName generation <> "\"}"
      account' account to = "{account=\"" <> label account <> "\",registrar=\"" <> label to <> "\"}"
      kind' left = "{kind=\"" <> leftKind left <> "\",upload=\"" <> (if leftUpload left then "true" else "false") <> "\"}"
      series =
        concat
          [ gauge "idr_sip_up" "Whether the gateway's Kamailio answers." ["idr_sip_up " <> bool up],
            gauge "idr_sip_status_time_seconds" "When the gateway wrote these metrics." ["idr_sip_status_time_seconds " <> shown now'],
            gauge "idr_sip_kamailio_start_time_seconds" "When the gateway's current Kamailio started." ["idr_sip_kamailio_start_time_seconds " <> shown started],
            gauge "idr_sip_kamailio_draining" "Replaced Kamailio generations that still serve their connections." ["idr_sip_kamailio_draining " <> shown (length (filter isDraining generations))],
            gauge "idr_sip_kamailio_up" "Whether a Kamailio generation answers the supervisor: one that does not may still pass calls, or hang without exiting." ["idr_sip_kamailio_up" <> of' generation <> " " <> bool answers | (generation, _, _, _, _, answers) <- kamailio],
            gauge "idr_sip_kamailio_shared_memory_bytes" "Shared memory of a Kamailio generation." ["idr_sip_kamailio_shared_memory_bytes" <> of' generation <> " " <> shown total | (generation, _, _, Just total, _, _) <- kamailio],
            gauge "idr_sip_kamailio_shared_memory_used_bytes" "Shared memory that a Kamailio generation uses: once none is left, it fails calls, and does not exit." ["idr_sip_kamailio_shared_memory_used_bytes" <> of' generation <> " " <> shown used | (generation, _, _, _, Just used, _) <- kamailio],
            gauge "idr_sip_calls" "Calls through the gateway." ["idr_sip_calls " <> shown dialogs],
            gauge "idr_sip_transactions" "SIP transactions in progress." ["idr_sip_transactions " <> shown (fromMaybe 0 (rpcValue transactions "current"))],
            counter "idr_sip_replies_total" "Final replies that the gateway relayed or sent, by class." ["idr_sip_replies_total{class=\"" <> class' <> "\"} " <> shown (fromMaybe 0 (rpcValue transactions class')) | class' <- ["2xx", "3xx", "4xx", "5xx", "6xx"]],
            gauge "idr_sip_instances" "Instances of an application, and those that take calls." (concat [["idr_sip_instances{application=\"" <> named <> "\"} " <> shown (length described), "idr_sip_instances_healthy{application=\"" <> named <> "\"} " <> shown (length [() | (_, _, True, _) <- described])] | (named, described) <- applications]),
            gauge "idr_sip_instance_calls" "Calls of an application's instance through the gateway." ["idr_sip_instance_calls{application=\"" <> named <> "\",address=\"" <> at' <> "\"} " <> shown calls | (named, described) <- applications, (at', _, _, calls) <- described],
            gauge "idr_sip_registration_held" "Whether this instance holds the lease of a provider account." ["idr_sip_registration_held" <> account' account to <> " " <> bool held | (account, to, held, _, _) <- registrations'],
            gauge "idr_sip_registration_registered" "Whether the provider accepted this instance's registration." ["idr_sip_registration_registered" <> account' account to <> " " <> bool accepted | (account, to, _, accepted, _) <- registrations'],
            gauge "idr_sip_trunk_servers" "Servers of a trunk that the gateway checks, and those that do not answer." (concat [["idr_sip_trunk_servers" <> labels <> " " <> shown (length found), "idr_sip_trunk_servers_down" <> labels <> " " <> shown (length (filter (not . snd) found))] | (app, named, found) <- checked, let labels = "{application=\"" <> app <> "\",trunk=\"" <> label named <> "\"}"]),
            gauge "idr_sip_banned_addresses" "Addresses that the gateway ignores." ["idr_sip_banned_addresses " <> shown bans],
            gauge "idr_sip_records_bytes" "Size of the complete records of a kind that the gateway still has, as those that its upload did not take yet; upload says whether the kind has one." ["idr_sip_records_bytes" <> kind' left <> " " <> shown (bytes left) | left <- kinds' records'],
            gauge "idr_sip_records_files" "Complete records of a kind that the gateway still has." ["idr_sip_records_files" <> kind' left <> " " <> shown (files left) | left <- kinds' records'],
            gauge "idr_sip_records_oldest_seconds" "How long the oldest complete record of a kind that the gateway still has has waited since it was complete." ["idr_sip_records_oldest_seconds" <> kind' left <> " " <> shown (oldest left) | left <- kinds' records'],
            counter "idr_sip_records_deleted_total" "Records that the gateway deleted, uploaded or not, to keep keepFree of its filesystem free." ["idr_sip_records_deleted_total " <> shown (deleted records')],
            gauge "idr_sip_records_deleted_time_seconds" "When the gateway last deleted records to keep keepFree of its filesystem free, or 0." ["idr_sip_records_deleted_time_seconds " <> shown (fromMaybe 0 (deletedAt records'))]
          ]
      -- Every series names the gateway, which may share the machine with
      -- others.
      gatewayLabel = "gateway=\"" <> label (fromMaybe unit (T.stripPrefix "idr-sip-" unit)) <> "\""
      unit = T.pack (takeFileName (reverse (dropWhile (== '/') (reverse (runtime paths')))))
      named' line
        | "#" `T.isPrefixOf` line = line
        | T.any (== '{') line = let (before, rest) = T.breakOn "{" line in before <> "{" <> gatewayLabel <> "," <> T.drop 1 rest
        | otherwise = let (before, rest) = T.breakOn " " line in before <> "{" <> gatewayLabel <> "}" <> rest
  saveText (runtime paths' </> "metrics.prom") (TE.encodeUtf8 (T.unlines (map named' series)))
  where
    shown :: (Show a) => a -> Text
    shown = T.pack . show
