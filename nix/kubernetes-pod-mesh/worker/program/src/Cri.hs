{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedLabels #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeFamilies #-}

-- The worker's container runtime. Host root opens its connections, since the
-- socket belongs to the worker's root.
module Cri (Cri, Container (..), serveRuntime, newCri, sandboxes, containers, execute, signal, followEvents) where

import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.Async (race_)
import Control.Exception (bracket, try)
import Control.Monad (forever, unless, void)
import Data.ByteString qualified as B
import Data.Int (Int64)
import Data.ProtoLens.Labels ()
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (removeIfExists)
import Network.GRPC.Client
import Network.GRPC.Client.StreamType.IO (nonStreaming, serverStreaming)
import Network.GRPC.Common
import Network.GRPC.Common.Protobuf
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import Proto.API.Cri qualified as C
import Proto.API.Tasks qualified as K
import Protocol
import System.Posix.Types (Fd (..))

newtype Cri = Cri FilePath

data Container = Container {ident :: Text, name :: Text, running :: Bool}
  deriving (Eq, Show)

type instance RequestMetadata (Protobuf C.RuntimeService method) = NoMetadata

type instance ResponseInitialMetadata (Protobuf C.RuntimeService method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf C.RuntimeService method) = NoMetadata

data Namespace = Namespace deriving (Show)

instance Default Namespace where def = Namespace

-- CRI's containers live in this namespace of containerd.
instance BuildMetadata Namespace where
  buildMetadata Namespace = [CustomMetadata "containerd-namespace" "k8s.io"]

type instance RequestMetadata (Protobuf K.Tasks method) = Namespace

type instance ResponseInitialMetadata (Protobuf K.Tasks method) = NoMetadata

type instance ResponseTrailingMetadata (Protobuf K.Tasks method) = NoMetadata

newCri :: FilePath -> Cri
newCri = Cri

-- Joins a private socket with connections that the helper opened.
serveRuntime :: FilePath -> FilePath -> IO ()
serveRuntime helper path = do
  removeIfExists path
  bracket (socket AF_UNIX Stream defaultProtocol) close $ \listener -> do
    bind listener (SockAddrUnix path)
    listen listener 16
    forever $ do
      (conn, _) <- accept listener
      void $ forkFinally (relay conn) (const (close conn))
  where
    relay conn = do
      (reply, fds) <- callWith 15 helper DialRuntime []
      case (reply :: Maybe Int, fds) of
        (Nothing, [Fd fd]) -> bracket (mkSocket fd) close $ \runtime -> race_ (copy conn runtime) (copy runtime conn)
        _ -> fail "No runtime connection"
    copy from to = do
      bytes <- recv from 65536
      unless (B.null bytes) (sendAll to bytes >> copy from to)

connected :: Cri -> (Connection -> IO a) -> IO a
connected (Cri path) = withConnection def (ServerUnix path)

-- Every sandbox that the runtime knows, running or not.
sandboxes :: Cri -> IO [Text]
sandboxes cri = within 20 . connected cri $ \conn -> do
  reply <- nonStreaming conn (rpc @(Protobuf C.RuntimeService "listPodSandbox")) defMessage
  pure [s ^. #id | s <- reply ^. #items]

-- The containers that run or are about to.
containers :: Cri -> Text -> IO [Container]
containers cri sandbox = within 20 . connected cri $ \conn -> do
  reply <- nonStreaming conn (rpc @(Protobuf C.RuntimeService "listContainers")) (defMessage & #filter .~ (defMessage & #podSandboxId .~ sandbox))
  pure
    [ Container (c ^. #id) (c ^. #metadata . #name) (c ^. #state == Proto C.CONTAINER_RUNNING)
    | c <- reply ^. #containers,
      c ^. #podSandboxId == sandbox,
      c ^. #state `elem` [Proto C.CONTAINER_RUNNING, Proto C.CONTAINER_CREATED]
    ]

-- Whether the command succeeded. Its output stays here.
execute :: Cri -> Text -> [Text] -> Int -> IO Bool
execute cri container command' seconds = within (seconds + 5) . connected cri $ \conn -> do
  reply <- nonStreaming conn (rpc @(Protobuf C.RuntimeService "execSync")) (defMessage & #containerId .~ container & #cmd .~ command' & #timeout .~ (fromIntegral seconds :: Int64))
  pure (reply ^. #exitCode == 0)

-- To the container's main process. False when that container is gone.
signal :: Cri -> Text -> Word -> IO Bool
signal cri container number = within 20 . connected cri $ \conn -> do
  result <- try (nonStreaming conn (rpc @(Protobuf K.Tasks "kill")) (defMessage & #containerId .~ container & #signal .~ fromIntegral number))
  case result of
    Right _ -> pure True
    Left e
      | grpcError e == GrpcNotFound -> pure False
      | otherwise -> fail ("Signal: " ++ show (grpcError e) ++ maybe "" ((": " ++) . T.unpack) (grpcErrorMessage e))

-- Reports the Pod UID of every container change. Returns when the stream ends.
followEvents :: Cri -> (Text -> IO ()) -> IO ()
followEvents cri emit = connected cri $ \conn -> race_ (awake conn) $
  serverStreaming conn (rpc @(Protobuf C.RuntimeService "getContainerEvents")) defMessage $ \next -> do
    let loop =
          next >>= \case
            NextElem event -> emit (event ^. #podSandboxStatus . #metadata . #uid) >> loop
            NoNextElem -> pure ()
    loop
  where
    -- http2 gives up a connection after 30 seconds without a frame, and
    -- containerd one that pings. An empty answer is neither.
    awake conn = forever $ do
      threadDelay 15000000
      nonStreaming conn (rpc @(Protobuf C.RuntimeService "listPodSandbox")) (defMessage & #filter .~ (defMessage & #id .~ "none"))
