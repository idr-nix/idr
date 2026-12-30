{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE TypeFamilies #-}
{-# OPTIONS_GHC -Wno-orphans #-}

-- The CSI node service of one driver for a worker in its own user namespace.
-- Kubelet in the worker reaches this service, which checks each request
-- against the API server and passes it on to the driver on the host.
module Main (main) where

import Api (copyCredential)
import Control.Concurrent (forkFinally, newEmptyMVar, readMVar, threadDelay, tryPutMVar)
import Control.Concurrent.Async (concurrently_, race_)
import Control.Concurrent.STM (atomically)
import Control.Exception (bracket, finally, fromException, mask, throwIO)
import Control.Monad (forM_, forever, unless, void, when)
import Control.Monad.Trans.Reader (ReaderT)
import Data.Aeson (FromJSON, eitherDecodeFileStrict')
import Data.ByteString qualified as B
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Host qualified
import IDR.Common.File (removeIfExists)
import IDR.Common.Log (describe, logLine, trySync)
import Kernel
import Metrics qualified
import Network.GRPC.Client (Connection, Server (ServerUnix), rpc, withConnection)
import Network.GRPC.Client.StreamType.IO (nonStreaming)
import Network.GRPC.Common
import Network.GRPC.Common.Protobuf
import Network.GRPC.Server (ServerParams (..), mkGrpcServer)
import Network.GRPC.Server.Protobuf (ProtobufMethodsOf)
import Network.GRPC.Server.Run
import Network.GRPC.Server.StreamType
import Network.GRPC.Spec (ClientHandler')
import Network.Socket qualified as N
import Network.Socket.ByteString qualified as N
import Proto.API.Csi qualified as P
import Proto.API.Registration qualified as R
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (stderr)
import System.Posix.Files (removeLink)
import System.Posix.Process (executeFile)
import System.Posix.Signals (Handler (Catch), installHandler, sigTERM)
import System.Posix.Types (Fd)
import System.Timeout (timeout)
import Types
import Volumes

type instance RequestMetadata (Protobuf P.Node method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf P.Node method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf P.Node method) = NoMetadata

type instance RequestMetadata (Protobuf P.Identity method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf P.Identity method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf P.Identity method) = NoMetadata

type instance RequestMetadata (Protobuf R.Registration method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf R.Registration method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf R.Registration method) = NoMetadata

main :: IO ()
main =
  getArgs >>= \case
    ["serve", file] -> decode file >>= serve
    ["driver", file] -> decode file >>= driver
    ["drained", file] -> decode file >>= drained
    ["outdated", file] -> decode file >>= outdatedVolumes
    "unused" : unit : clients@(_ : _) -> Host.unused unit clients
    ["outdated-host", file] -> decode file >>= Host.enter file
    "outdated-kubelet" : file : metrics -> decode file >>= Host.outdated (listToMaybe metrics)
    _ -> fail "Usage: idr-csi-node serve SETTINGS | driver SETTINGS | drained SETTINGS | outdated SETTINGS | outdated-host SETTINGS | unused (rbd|UNIT) CLIENT..."

decode :: (FromJSON a) => FilePath -> IO a
decode file = eitherDecodeFileStrict' file >>= either (fail . ((file ++ ": ") ++)) pure

-- The driver needs the Node's name, which enrollment can assign. Topology
-- options make it read the Node's labels once at its start.
driver :: Settings -> IO ()
driver settings = do
  worker <- waiting
  arguments <- decode settings.arguments
  removeIfExists settings.backend
  copied <- trySync . withMounts worker $ \namespace -> copyCredential settings worker namespace (settings.state </> "driver.pem")
  either (logLine . ("No API credential for the driver yet: " ++) . describe) pure copied
  executeFile settings.program False (arguments ++ ["--nodeid=" ++ T.unpack worker.node, "--endpoint=unix://" ++ settings.backend]) Nothing
  where
    -- A deployment must not fail because the worker starts later.
    waiting = trySync (currentWorker settings) >>= either (const (threadDelay 1000000 >> waiting)) pure

-- For the drain: 0 when no volume is left, 1 when some are, anything else
-- when that is unknown.
drained :: Settings -> IO ()
drained settings =
  trySync (readRecords settings) >>= \case
    Left e -> logLine (describe e) >> exitWith (ExitFailure 2)
    Right records -> do
      let held = ["Pod volume " <> label t | t <- M.keys records.grants] ++ ["Staged volume " <> h | h <- M.keys records.stages]
      forM_ held (T.hPutStrLn stderr)
      unless (null held) $ exitWith (ExitFailure 1)

-- For the drain: the PersistentVolumes staged with credentials that their
-- Secret no longer holds, until they are unstaged. Exit status 75 while a
-- Secret has not been read yet, or while Ceph does not accept what it holds.
outdatedVolumes :: Settings -> IO ()
outdatedVolumes settings = do
  records <- readRecords settings
  let found = replaced records
      stale = [c | (_, c, Just True) <- found]
  when (or [isNothing known | (_, _, known) <- found]) $ pending "A stage Secret has not been read yet"
  unless (all (keyAccepted records) stale) $ pending "Ceph has not accepted the new key of a stage Secret"
  mapM_ T.putStrLn (nubOrd [c.volume | c <- stale])
  where
    pending reason = T.hPutStrLn stderr reason >> exitWith (ExitFailure 75)

-- A worker's unit can restart while its namespaces and Pods live on. Only a
-- new generation needs new sockets, and only a missing one ends them.
serve :: Settings -> IO ()
serve settings = do
  stopping <- newEmptyMVar
  _ <- installHandler sigTERM (Catch (void (tryPutMVar stopping ()))) Nothing
  service <- start settings
  said <- newIORef Nothing
  let report e = do
        let reason = describe e
        before <- readIORef said
        when (before /= Just reason) $ writeIORef said (Just reason) >> logLine ("Waiting for the worker: " ++ reason)
      wait e = report e >> paused service
      generation worker = do
        result <- trySync (worksFor settings service worker `race_` superseded service worker)
        either (\e -> report e >> threadDelay 2000000) (const (writeIORef said Nothing)) result
  readMVar stopping `race_` forever (trySync (currentWorker settings) >>= either wait generation)
  where
    paused service = trySync (awaitChange service (either (const True) (const False) <$> trySync (currentWorker settings))) >>= either (const (threadDelay 2000000)) pure
    same worker = either (const False) (\found -> found.generation == worker.generation) <$> trySync (currentWorker settings)
    superseded service worker = do
      awaitChange service (same worker)
      unchanged <- same worker
      if unchanged then superseded service worker else logLine "The worker's namespaces ended"

worksFor :: Settings -> Service -> Worker -> IO ()
worksFor settings service worker = do
  let registration = settings.driver <> "-reg.sock"
      endpoint = T.intercalate "/" [worker.kubelet, "plugins", settings.driver, "csi.sock"]
      root = T.unpack worker.kubelet
  -- Kubelet creates both parents after checking that a new worker starts
  -- with an empty root. Registering even one driver earlier blocks that check.
  withMounts worker $ \namespace ->
    withWorkerDirectory namespace (root </> "plugins_registry") $ \registry ->
      withWorkerDirectory namespace (root </> "plugins") $ \plugins -> do
        uid <- owner worker
        ensureDirectory plugins settings.driver uid $ \plugin -> do
          node <- mkGrpcServer quiet (fromMethods (identity service settings) <> fromMethods (nodeMethods service settings))
          register <- mkGrpcServer quiet (fromMethods (registrar settings endpoint))
          logLine ("Serving " ++ T.unpack settings.driver ++ " for " ++ T.unpack worker.node ++ " in " ++ T.unpack worker.generation)
          listen settings.state plugin uid "csi.sock" node (sweep `race_` (newIORef M.empty >>= reporting) `race_` (newIORef [] >>= checking) `race_` (answering Nothing >> listen settings.state registry uid registration register (forever (threadDelay 60000000 >> answering Nothing))))
  where
    -- Kubelet calls the driver while it registers it. Without a driver there
    -- are no requests whose failures could raise an alert.
    -- The probe itself must finish to report a driver that accepts the
    -- connection but never answers it.
    probe = do
      reply <- timeout 10000000 (backendCall settings $ \c -> nonStreaming c (rpc @(Protobuf P.Identity "probe")) defMessage)
      when (isNothing reply) (fail "Driver probe timed out")
    answering said =
      Metrics.observed service.metrics "DriverProbe" (either (const "Unavailable") (const "ok")) (trySync probe) >>= \case
        Right () -> pure ()
        Left e -> do
          let reason = describe e
          unless (said == Just reason) $ logLine ("Waiting for the driver on the host: " ++ reason)
          threadDelay 500000
          answering (Just reason)
    reporting said = forever $ do
      found <- trySync (publishMetrics service)
      forM_ found $ \outdated -> do
        before <- readIORef said
        forM_ (M.toList (M.differenceWith (\pods known -> if pods == known then Nothing else Just pods) outdated before)) $ \(volume, pods) ->
          logLine . T.unpack $ "The PersistentVolume " <> volume <> " is mounted with a CephX key that its Secret no longer holds. Pods on the worker that use it: " <> (if null pods then "none" else T.intercalate ", " pods)
        writeIORef said outdated
      threadDelay 15000000
    sweep = forever $ do
      threadDelay 60000000
      result <- trySync (reconcile service (forwardUnpublish settings) (forwardUnstage settings))
      either (logLine . ("Cannot check staged volumes: " ++) . describe) pure result
    checking said = forever $ do
      failures <- either (\e -> ["Cannot read the stage Secrets: " ++ describe e]) id <$> trySync (refreshSecrets service)
      before <- readIORef said
      unless (failures == before) $ do
        forM_ failures logLine
        writeIORef said failures
      threadDelay 60000000

-- Serves gRPC on a private socket and relays the worker's connections to it.
-- Kubelet's directory watch sees the worker's socket only once it works.
listen :: FilePath -> Fd -> Word -> Text -> _ -> IO () -> IO ()
listen state directory uid name server wait = do
  let private = state </> T.unpack name
  removeIfExists private
  forkServer def ServerConfig {serverInsecure = Just (InsecureUnix private), serverSecure = Nothing} server $ \running -> do
    _ <- atomically (getInsecureSocket running)
    bracket (listenIn directory name uid >>= N.mkSocket) N.close $ \front ->
      (relay private front `race_` waitServer running `race_` wait)
        `finally` trySync (removeLink (fdPath directory </> T.unpack name))

relay :: FilePath -> N.Socket -> IO ()
relay private front = forever $ mask $ \restore -> do
  (client, _) <- restore (N.accept front)
  forkFinally
    ( restore
        ( bracket (N.socket N.AF_UNIX N.Stream N.defaultProtocol) N.close $ \service -> do
            N.connect service (N.SockAddrUnix private)
            pump client service `concurrently_` pump service client
        )
    )
    (const (N.close client))
  where
    pump from to = do
      bytes <- N.recv from 65536
      if B.null bytes
        then N.shutdown to N.ShutdownSend
        else N.sendAll to bytes >> pump from to

-- Failures are logged in one line by rethrow.
quiet :: ServerParams
quiet = def {serverTopLevel = \handle unmask request respond -> void (trySync (handle unmask request respond))}

-- Passes a failure on to kubelet, counted and logged in one line.
rethrow :: Service -> T.Text -> IO a -> IO a
rethrow service operation action =
  Metrics.observed service.metrics operation (either fst (const "ok")) (either (Left . classified) Right <$> trySync action) >>= \case
    Right value -> pure value
    Left (code, failure) -> do
      logLine (T.unpack operation ++ ": " ++ T.unpack code ++ ": " ++ maybe "" T.unpack failure.grpcErrorMessage)
      throwIO failure
  where
    classified e = case fromException e of
      Just (known :: GrpcException) -> (T.drop 4 (T.pack (show known.grpcError)), known)
      Nothing -> ("Internal", GrpcException GrpcInternal (Just (T.pack (describe e))) Nothing [])

-- A connection to the driver for one call, so that its restart needs no care.
backendCall :: Settings -> (_ -> IO a) -> IO a
backendCall settings = withConnection def (ServerUnix settings.backend)

identity :: Service -> Settings -> Methods IO (ProtobufMethodsOf P.Identity)
identity service settings =
  Method (mkNonStreaming (counted "Capabilities" . toDriver settings (rpc @(Protobuf P.Identity "getPluginCapabilities"))))
    . Method (mkNonStreaming (counted "Info" . toDriver settings (rpc @(Protobuf P.Identity "getPluginInfo"))))
    . Method (mkNonStreaming (counted "Probe" . toDriver settings (rpc @(Protobuf P.Identity "probe"))))
    $ NoMoreMethods
  where
    counted :: T.Text -> IO a -> IO a
    counted = rethrow service

-- In the order of the methods' names.
nodeMethods :: Service -> Settings -> Methods IO (ProtobufMethodsOf P.Node)
nodeMethods service settings =
  Method (mkNonStreaming $ \(Proto r) -> counted "Expand" (expand service r (toDriver settings (rpc @(Protobuf P.Node "nodeExpandVolume")) . Proto)))
    . Method (mkNonStreaming (counted "NodeCapabilities" . fmap grouping . toDriver settings (rpc @(Protobuf P.Node "nodeGetCapabilities"))))
    . Method (mkNonStreaming (counted "NodeInfo" . toDriver settings (rpc @(Protobuf P.Node "nodeGetInfo"))))
    . Method (mkNonStreaming $ \(Proto r) -> counted "Stats" (stats service r >>= toDriver settings (rpc @(Protobuf P.Node "nodeGetVolumeStats")) . Proto))
    . Method (mkNonStreaming $ \(Proto r) -> done "Publish" (publish service (void . toDriver settings (rpc @(Protobuf P.Node "nodePublishVolume")) . Proto) r))
    . Method (mkNonStreaming $ \(Proto r) -> done "Stage" (stage service (void . toDriver settings (rpc @(Protobuf P.Node "nodeStageVolume")) . Proto) unstaging r))
    . Method (mkNonStreaming $ \(Proto r) -> done "Unpublish" (unpublish service unpublishing r))
    . Method (mkNonStreaming $ \(Proto r) -> done "Unstage" (unstage service unpublishing unstaging r))
    $ NoMoreMethods
  where
    unpublishing = forwardUnpublish settings
    unstaging = forwardUnstage settings
    counted :: T.Text -> IO a -> IO a
    counted = rethrow service
    done operation action = counted operation (defMessage <$ action)
    -- VOLUME_MOUNT_GROUP: this service applies fsGroup.
    grouping response = response & #capabilities %~ (++ [defMessage & #rpc .~ (defMessage & #type' .~ 6)])

registrar :: Settings -> Text -> Methods IO (ProtobufMethodsOf R.Registration)
registrar settings endpoint =
  Method (mkNonStreaming $ \_ -> pure (defMessage & #type' .~ "CSIPlugin" & #name .~ settings.driver & #endpoint .~ endpoint & #supportedVersions .~ ["1.0.0"]))
    $ Method
      ( mkNonStreaming $ \(status :: Proto R.RegistrationStatus) -> do
          unless (status ^. #pluginRegistered) . logLine $ "Kubelet refused the registration: " ++ T.unpack (status ^. #error)
          pure defMessage
      )
    $ NoMoreMethods

forwardUnpublish :: Settings -> P.NodeUnpublishVolumeRequest -> IO ()
forwardUnpublish settings r = void (backendCall settings $ \c -> nonStreaming c (rpc @(Protobuf P.Node "nodeUnpublishVolume")) (Proto r))

forwardUnstage :: Settings -> P.NodeUnstageVolumeRequest -> IO ()
forwardUnstage settings r = void (backendCall settings $ \c -> nonStreaming c (rpc @(Protobuf P.Node "nodeUnstageVolume")) (Proto r))

toDriver :: Settings -> ClientHandler' NonStreaming (ReaderT Connection IO) rpc -> Input rpc -> IO (Output rpc)
toDriver settings call request = backendCall settings $ \c -> nonStreaming c call request
