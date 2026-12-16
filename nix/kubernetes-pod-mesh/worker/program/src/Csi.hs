{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies #-}

-- Kubelet's side of the projected files: an ephemeral CSI driver without
-- volumes of its own, and its registration.
module Csi (Publish (..), serve, join) where

import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.Async (race_)
import Control.Exception (SomeException, bracket, throwIO, try)
import Control.Monad (forever, unless, void)
import Data.ByteString qualified as B
import Data.Map.Strict (Map)
import Data.ProtoLens.Labels ()
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (removeIfExists)
import IDR.Common.Log (describe, logLine, trySync)
import Network.GRPC.Common
import Network.GRPC.Common.Protobuf
import Network.GRPC.Server
import Network.GRPC.Server.Protobuf (ProtobufMethodsOf)
import Network.GRPC.Server.Run
import Network.GRPC.Server.StreamType
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import Proto.API.Csi qualified as C
import Proto.API.Registration qualified as R
import Protocol (Volume (..))
import System.Posix.Types (Fd (..))

type instance RequestMetadata (Protobuf C.Identity method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf C.Identity method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf C.Identity method) = NoMetadata

type instance RequestMetadata (Protobuf C.Node method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf C.Node method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf C.Node method) = NoMetadata

type instance RequestMetadata (Protobuf R.Registration method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf R.Registration method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf R.Registration method) = NoMetadata

data Publish = Publish
  { node :: Text,
    publish :: Volume -> Map Text Text -> IO (),
    unpublish :: Volume -> IO (),
    registered :: Bool -> IO ()
  }

driver :: Text
driver = "mesh.idr.io"

-- Kubelet retries every failure with a delay of its own.
guarded :: String -> IO a -> IO a
guarded what action =
  trySync action >>= \case
    Right value -> pure value
    Left err -> do
      logLine (what ++ ": " ++ describe err)
      throwIO GrpcException {grpcError = GrpcUnavailable, grpcErrorMessage = Just (T.pack (describe err)), grpcErrorDetails = Nothing, grpcErrorMetadata = []}

serve :: FilePath -> Publish -> IO ()
serve path handlers = forever $ do
  removeIfExists path
  result <- trySync $ do
    -- `guarded` has logged what there is to say about a failure.
    server <- mkGrpcServer def {serverTopLevel = \handler unmask request respond -> void (try @SomeException (handler unmask request respond))} (fromServices services)
    runServer def (ServerConfig {serverInsecure = Just (InsecureUnix path), serverSecure = Nothing}) server
  either (logLine . ("CSI server: " ++) . describe) pure result
  threadDelay 1000000
  where
    services = Service identity (Service node' (Service registration NoMoreServices))
    identity :: Methods IO (ProtobufMethodsOf C.Identity)
    identity =
      Method (mkNonStreaming (\(_ :: Proto C.GetPluginCapabilitiesRequest) -> pure defMessage))
        . Method (mkNonStreaming (\(_ :: Proto C.GetPluginInfoRequest) -> pure (defMessage & #name .~ driver & #vendorVersion .~ "1")))
        . Method (mkNonStreaming (\(_ :: Proto C.ProbeRequest) -> pure defMessage))
        $ NoMoreMethods
    node' :: Methods IO (ProtobufMethodsOf C.Node)
    node' =
      Method (mkNonStreaming (\(_ :: Proto C.NodeGetCapabilitiesRequest) -> pure defMessage))
        . Method (mkNonStreaming (\(_ :: Proto C.NodeGetInfoRequest) -> pure (defMessage & #nodeId .~ handlers.node)))
        . Method
          ( mkNonStreaming $ \(r :: Proto C.NodePublishVolumeRequest) -> guarded "Publish" $ do
              volume <- target (r ^. #targetPath)
              unless (r ^. #readonly) (fail "The volume has to be read-only")
              handlers.publish volume (r ^. #volumeContext)
              pure defMessage
          )
        . Method
          ( mkNonStreaming $ \(r :: Proto C.NodeUnpublishVolumeRequest) -> guarded "Unpublish" $ do
              volume <- target (r ^. #targetPath)
              handlers.unpublish volume
              pure defMessage
          )
        $ NoMoreMethods
    registration :: Methods IO (ProtobufMethodsOf R.Registration)
    registration =
      Method
        ( mkNonStreaming $ \(_ :: Proto R.InfoRequest) ->
            pure (defMessage & #type' .~ "CSIPlugin" & #name .~ driver & #endpoint .~ "/var/lib/kubelet/plugins/mesh.idr.io/csi.sock" & #supportedVersions .~ ["1.0.0"])
        )
        . Method
          ( mkNonStreaming $ \(r :: Proto R.RegistrationStatus) -> do
              unless (r ^. #pluginRegistered) (logLine ("Kubelet refused the driver: " ++ T.unpack (r ^. #error)))
              handlers.registered (r ^. #pluginRegistered)
              pure defMessage
          )
        $ NoMoreMethods

-- The only paths that kubelet uses for an inline volume.
target :: Text -> IO Volume
target path = case T.splitOn "/" path of
  ["", "var", "lib", "kubelet", "pods", pod, "volumes", "kubernetes.io~csi", volume, "mount"] -> pure (Volume pod volume)
  _ -> fail "Unexpected target path"

-- Kubelet's sockets lie in the worker's directory, whose descriptors the
-- helper hands over. They lead to the server's private socket.
join :: FilePath -> Fd -> IO ()
join path (Fd fd) = bracket (mkSocket fd) close $ \listener -> forever $ do
  (conn, _) <- accept listener
  void $ forkFinally (relay conn) (const (close conn))
  where
    relay conn = bracket (socket AF_UNIX Stream defaultProtocol) close $ \server -> do
      connect server (SockAddrUnix path)
      race_ (copy conn server) (copy server conn)
    copy from to = do
      bytes <- recv from 65536
      unless (B.null bytes) (sendAll to bytes >> copy from to)
