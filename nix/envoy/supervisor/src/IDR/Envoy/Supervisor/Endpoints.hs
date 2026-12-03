-- Mesh EDS subscriptions. Envoy sees the installed peers of its own workload
-- and connects to their application port. A cluster removed during a reload
-- keeps receiving updates while the serving Envoy still needs it.
module IDR.Envoy.Supervisor.Endpoints
  ( prepareEndpoints,
    resetEndpoints,
    retireEndpoints,
    withEndpointUpdates,
  )
where

import Control.Concurrent (forkIO, killThread, newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Exception (bracket)
import Control.Monad (forM_, forever, guard, unless, void, when)
import Data.Aeson (FromJSON (..), Value, eitherDecodeStrict', object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (catMaybes, isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (readOptionalFile, removeIfExists)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Envoy.Supervisor.Applied (Response (..))
import IDR.Envoy.Supervisor.Runtime
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.INotify (EventVariety (Delete, MoveIn, MoveOut), addWatch, withINotify)
import System.IO (SeekMode (AbsoluteSeek))
import System.Posix.IO (LockRequest (WriteLock), OpenFileFlags (cloexec, creat, nofollow), OpenMode (ReadWrite), closeFd, defaultFileFlags, openFd, waitToSetLock)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Source = Source {peer :: Text, port :: Int} deriving (Eq, Ord)

peerDirectory :: FilePath
peerDirectory = "/run/idr-mesh/peers"

label :: Source -> Text
label s = "idr-mesh-" <> peer s <> "-" <> T.pack (show (port s))

hex :: Char -> Bool
hex c = ('0' <= c && c <= '9') || ('a' <= c && c <= 'f')

sourceNamed :: Text -> Maybe Source
sourceNamed name = do
  ["idr", "mesh", ident, number] <- pure (T.splitOn "-" name)
  guard (T.length ident == 12 && T.all hex ident)
  p <- readMaybe (T.unpack number)
  let s = Source ident p
  guard (p > 0 && p <= 65535 && label s == name)
  pure s

directory :: Runtime -> FilePath
directory (Runtime root) = root </> "xds" </> "endpoints"

target :: Runtime -> Source -> FilePath
target run s = directory run </> T.unpack (label s) </> "endpoints.json"

-- Only the path and subscription name emitted together by meshClusters.
-- User-defined EDS clusters may subscribe to files or a remote server.
sources :: Runtime -> [Value] -> Set Source
sources run = Set.fromList . mapMaybe (parseMaybe (withObject "cluster" managed))
  where
    managed c = do
      eds <- c .: "eds_cluster_config"
      name <- eds .: "service_name"
      s <- maybe (fail "other EDS subscription") pure (sourceNamed name)
      config <- eds .: "eds_config"
      file <- config .: "path_config_source"
      path <- file .: "path"
      guard (path == target run s)
      pure s

data Member = Member {address :: Text, weight :: Int, state :: Maybe Text}

instance FromJSON Member where
  parseJSON = withObject "peer instance" $ \o -> Member <$> o .: "address" <*> o .:? "weight" .!= 1 <*> o .:? "state"

-- Mesh addresses have eight full lowercase hextets. The middle 48 bits
-- identify the service, including for a peer reached through a local link.
members :: Source -> Value -> Parser [(Member, Text)]
members source = withObject "mesh peers" $ \o -> do
  thisVersion o
  eligible <- o .: "instances"
  detailed <- o .:? "members"
  let ready = Set.fromList (map address eligible)
      health m = case state m of
        Just "ready" | Set.member (address m) ready -> "HEALTHY"
        Just "draining" -> "DRAINING"
        _ -> "UNHEALTHY"
      -- Previous netd versions list all eligible instances in this field.
      found = maybe [(m, "HEALTHY") | m <- eligible] (map (\m -> (m, health m))) detailed
      valid m = case T.splitOn ":" (address m) of
        groups@[ula, _, _, a, b, c, _, _] ->
          "fd" `T.isPrefixOf` ula
            && all (\g -> T.length g == 4 && T.all hex g) groups
            && a <> b <> c == peer source
            && weight m >= 1
            && weight m <= 10000
        _ -> False
      addresses = map (address . fst) found
  unless (all valid (map fst found) && Set.size (Set.fromList addresses) == length addresses) $
    fail "Invalid or duplicate mesh endpoint"
  pure found

assignment :: Source -> [(Member, Text)] -> Value
assignment source found =
  object
    [ "@type" .= ("type.googleapis.com/envoy.config.endpoint.v3.ClusterLoadAssignment" :: Text),
      "cluster_name" .= label source,
      "endpoints" .= [object ["lb_endpoints" .= map endpoint found]]
    ]
  where
    endpoint (m, health) =
      object
        [ "endpoint" .= object ["address" .= object ["socket_address" .= object ["address" .= address m, "port_value" .= port source]]],
          "load_balancing_weight" .= weight m,
          "health_status" .= health
        ]

-- The reload command prepares files before publishing CDS. Serialize that
-- read and write with the watcher's so an older snapshot cannot land last.
locked :: Runtime -> IO a -> IO a
locked (Runtime root) action =
  bracket (openFd (root </> "mesh-eds.lock") ReadWrite defaultFileFlags {creat = Just 0o600, cloexec = True, nofollow = True}) closeFd $ \fd -> do
    waitToSetLock fd (WriteLock, AbsoluteSeek, 0, 0)
    action

-- A missing or unreadable view keeps its last assignment; on first use the
-- cluster starts empty. A valid empty view explicitly withdraws every host.
refresh :: Runtime -> Source -> IO (Maybe String)
refresh run s = do
  let out = target run s
      input = peerDirectory </> T.unpack (peer s) ++ ".json"
  previous <- readOptionalFile out
  readPeer <- trySync (readOptionalFile input)
  let parsed = do
        bytes <- either (Left . describe) Right readPeer
        traverse (\raw -> eitherDecodeStrict' raw >>= parseEither (members s)) bytes
      writeMembers ms = do
        let next = discoveryResponse [assignment s ms]
        unless (previous == Just next) $ do
          createDirectoryIfMissing True (takeDirectory out)
          put next out
  case parsed of
    Right (Just found) -> Nothing <$ writeMembers found
    other -> do
      unless (isJust previous) $ writeMembers []
      pure (either (Just . ((input ++ ": ") ++)) (const Nothing) other)

prepareEndpoints :: Runtime -> [Value] -> IO ()
prepareEndpoints run clusters =
  unless (Set.null wanted) $ locked run $ forM_ wanted $ \s -> refresh run s >>= mapM_ logLine
  where
    wanted = sources run clusters

installed :: Runtime -> IO (Set Source)
installed run@(Runtime root) = do
  Response _ clusters <- decodeFile (root </> "xds" </> "clusters" </> "cds.json")
  pure (sources run clusters)

-- Keep the watched directories while Envoy runs. Removing the assignment
-- prevents a later subscription with a missing peer file inheriting it.
prune :: Runtime -> Set Source -> IO ()
prune run keep = do
  paths <- files (directory run)
  forM_ (mapMaybe (sourceNamed . T.pack . takeFileName) paths) $ \s ->
    unless (Set.member s keep) $ removeIfExists (target run s)

retireEndpoints :: Runtime -> IO ()
retireEndpoints run = do
  used <- doesDirectoryExist (directory run)
  when used $ locked run (installed run >>= prune run)

resetEndpoints :: Runtime -> IO ()
resetEndpoints run = prune run Set.empty

-- Both the CDS file and mesh snapshots are replaced by rename. Coalesce
-- bursts and periodically reconcile in case the directory or watch was
-- unavailable. A read error cannot interrupt a serving Envoy.
withEndpointUpdates :: Runtime -> IO a -> IO a
withEndpointUpdates run@(Runtime root) action =
  bracket (forkIO retry) killThread (const action)
  where
    retry = forever $ do
      result <- trySync $ withINotify $ \notify -> do
        changed <- newEmptyMVar
        let wake _ = void (tryPutMVar changed ())
        _ <- addWatch notify [MoveIn] (BC.pack (root </> "xds" </> "clusters")) wake
        havePeers <- doesDirectoryExist peerDirectory
        when havePeers $ void (addWatch notify [MoveIn, MoveOut, Delete] (BC.pack peerDirectory) wake)
        let loop earlier = do
              active <- doesDirectoryExist (directory run)
              problems <- if active then locked run (installed run >>= fmap catMaybes . mapM (refresh run) . Set.toList) else pure []
              when (problems /= earlier) $ mapM_ logLine problems
              event <- timeout 30000000 (takeMVar changed)
              when (havePeers || isJust event) $ loop problems
        loop []
      case result of
        Left failure -> logLine ("Watching mesh endpoints: " ++ describe failure) >> threadDelay 1000000
        Right () -> pure ()
