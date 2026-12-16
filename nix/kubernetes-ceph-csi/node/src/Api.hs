-- Reads the objects that decide whether the worker may use a volume. The
-- worker's own Node credential suffices for them: the API server is
-- verified, so its answers hold even if the worker tampers with the files.
module Api (Reader, newReader, copyCredential, Claimed (..), claimed, attached, detached, Attached (..), at, txt, active, credentialDigest, secretFields, secretData) where

import Control.Exception (throwIO)
import Control.Monad (unless)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.Foldable (toList)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, trySync)
import IDR.Kubernetes.Client (Body (None), Client, Endpoint (..), newClient, request)
import Kernel (readWorkerFile)
import Network.GRPC.Common (GrpcError (..), GrpcException (..))
import System.FilePath ((</>))
import System.Posix.Types (Fd)
import Types

at :: Value -> [Key] -> Value
at = foldl (\v k -> case v of Object o -> fromMaybe Null (K.lookup k o); _ -> Null)

txt :: Value -> [Key] -> Text
txt v path = case at v path of String s -> s; _ -> ""

-- Retryable: the answer is unknown, so nothing is decided.
unavailable :: Text -> IO a
unavailable message = throwIO (GrpcException GrpcUnavailable (Just message) Nothing [])

-- Copies kubelet's client certificate and key, which can rotate, to a file
-- for one program. A link in the worker's file resolves in its own view. The
-- copy changes only with the credential, since a client keeps its
-- connections until then.
copyCredential :: Settings -> Worker -> Fd -> FilePath -> IO ()
copyCredential settings worker namespace path = do
  pair <- case (settings.credentials, worker.credential) of
    ([], Just rotating) -> do
      owner <- maybe (fail "The worker has no root ID") pure (rootId worker)
      readWorkerFile namespace owner rotating
    ([], Nothing) -> fail "The worker has no API credential"
    (files, _) -> B.intercalate "\n" <$> mapM B.readFile files
  copied <- readOptionalFile path
  unless (copied == Just pair) $ do
    file <- privateFile path
    write Atomic (Just 0o600) file pair

-- The service's client, made at its first request. Until the CA bundle can
-- be read, requests fail as unavailable.
data Reader = Reader {settings :: Settings, client :: IORef (Maybe Client)}

newReader :: Settings -> IO Reader
newReader settings = Reader settings <$> newIORef Nothing

credentialFile :: Settings -> FilePath
credentialFile settings = settings.state </> "client.pem"

-- An answer of the API server, whatever its status.
fetch :: Reader -> Worker -> Fd -> Text -> IO (Int, Value)
fetch reader worker namespace path = do
  let settings = reader.settings
  copyCredential settings worker namespace (credentialFile settings)
  answer <- trySync $ do
    known <- readIORef reader.client
    client <- case known of
      Just c -> pure c
      Nothing -> do
        c <- newClient Endpoint {server = settings.server, tlsServerName = settings.tlsServerName, caFile = settings.caFile, certFile = credentialFile settings, keyFile = credentialFile settings}
        c <$ writeIORef reader.client (Just c)
    request client "GET" (settings.prefix <> path) [] None
  case answer of
    Right (n, v) | n >= 200 -> pure (n, v)
    Right _ -> unavailable ("No answer from the API server for " <> path)
    -- An HTTP client's error spans several lines.
    Left e -> unavailable ("No answer from the API server for " <> path <> ": " <> T.unwords (T.words (T.pack (describe e))))

get :: Reader -> Worker -> Fd -> Text -> IO (Maybe Value)
get reader worker namespace path =
  fetch reader worker namespace path >>= \case
    (200, v) | v /= Null -> pure (Just v)
    (404, _) -> pure Nothing
    (n, _) -> unavailable ("The API server answered " <> T.pack (show n) <> " for " <> path)

require :: Text -> Maybe Value -> IO Value
require what = maybe (refuse (what <> " does not exist")) pure

refuse :: Text -> IO a
refuse message = throwIO (GrpcException GrpcPermissionDenied (Just message) Nothing [])

must :: Bool -> Text -> IO ()
must ok message = unless ok (refuse message)

strings :: Value -> Map Text Text
strings v = case fromJSON v of Success m -> m; Error _ -> mempty

list :: Value -> [Value]
list v = case v of Array a -> toList a; _ -> []

active :: Value -> Bool
active v = at v ["metadata", "deletionTimestamp"] == Null

-- A volume that the attach controller has attached to this Node.
data Attached = Attached
  { attachment :: Text,
    volume :: Value,
    attributes :: Map Text Text,
    published :: Map Text Text,
    fsType :: Text,
    mountFlags :: [Text],
    block :: Bool,
    -- The Secret with the stage credentials, as namespace/name.
    stageSecret :: Maybe Text
  }

attached :: Reader -> Worker -> Fd -> Text -> IO Attached
attached reader worker namespace handle = do
  let settings = reader.settings
      digest = T.pack (show (hash (T.encodeUtf8 (handle <> settings.driver <> worker.node)) :: Digest SHA256))
      attachment = "csi-" <> digest
  va <- get reader worker namespace ("/apis/storage.k8s.io/v1/volumeattachments/" <> attachment) >>= require "The volume's attachment"
  let name = txt va ["spec", "source", "persistentVolumeName"]
  must (txt va ["spec", "attacher"] == settings.driver && txt va ["spec", "nodeName"] == worker.node) "The attachment belongs to another Node or driver"
  must (active va && at va ["status", "attached"] == Bool True) "The volume is not attached to this Node"
  must (component name) "The attachment names no PersistentVolume"
  pv <- get reader worker namespace ("/api/v1/persistentvolumes/" <> name) >>= require "The PersistentVolume"
  must (txt pv ["spec", "csi", "driver"] == settings.driver && txt pv ["spec", "csi", "volumeHandle"] == handle) "The PersistentVolume has another driver or handle"
  pure
    Attached
      { attachment,
        volume = pv,
        attributes = strings (at pv ["spec", "csi", "volumeAttributes"]),
        published = strings (at va ["status", "attachmentMetadata"]),
        fsType = txt pv ["spec", "csi", "fsType"],
        mountFlags = [s | String s <- list (at pv ["spec", "mountOptions"])],
        block = txt pv ["spec", "volumeMode"] == "Block",
        stageSecret = case (txt pv (reference ++ ["namespace"]), txt pv (reference ++ ["name"])) of
          (ns, secret) | component ns && component secret -> Just (ns <> "/" <> secret)
          _ -> Nothing
      }
  where
    reference = ["spec", "csi", "nodeStageSecretRef"]

-- Tells credentials apart without keeping them.
credentialDigest :: Map Text B.ByteString -> Text
credentialDigest fields = T.pack (show (hash (B.concat [framed (T.encodeUtf8 k) <> framed v | (k, v) <- M.toAscList fields]) :: Digest SHA256))
  where
    framed b = BC.pack (show (B.length b)) <> ":" <> b

-- A Secret's data as kubelet passes it to the driver, if it is valid.
secretFields :: Value -> Maybe (Map Text B.ByteString)
secretFields = traverse (either (const Nothing) Just . B64.decode . T.encodeUtf8) . strings . (`at` ["data"])

-- A Secret's data, or nothing if the Secret is gone. The Node may read the
-- Secret only while one of its Pods uses a volume that names it.
secretData :: Reader -> Worker -> Fd -> Text -> IO (Maybe (Map Text B.ByteString))
secretData reader worker namespace ref = do
  let (ns, name) = T.drop 1 <$> T.breakOn "/" ref
  found <- get reader worker namespace ("/api/v1/namespaces/" <> ns <> "/secrets/" <> name)
  traverse (maybe (unavailable ("Invalid data in the Secret " <> ref)) pure . secretFields) found

data Claimed = Claimed {object :: Value, isolated, readonly :: Bool, group :: Maybe (Word, Bool)}

-- A live Pod of this Node that uses the volume through its bound claim.
claimed :: Reader -> Worker -> Fd -> Value -> Text -> Text -> Text -> IO Claimed
claimed reader worker namespace pv uid podNamespace podName = do
  let settings = reader.settings
      claimNamespace = txt pv ["spec", "claimRef", "namespace"]
      claimName = txt pv ["spec", "claimRef", "name"]
      volume = txt pv ["metadata", "name"]
  must (component podNamespace && component podName && component claimName) "Invalid Pod or claim name"
  must (podNamespace == claimNamespace) "The Pod's namespace does not own the claim"
  pod <- get reader worker namespace ("/api/v1/namespaces/" <> podNamespace <> "/pods/" <> podName) >>= require "The Pod"
  must (txt pod ["metadata", "uid"] == uid && txt pod ["spec", "nodeName"] == worker.node) "The Pod is another one or runs elsewhere"
  must (txt pod ["status", "phase"] `notElem` ["Succeeded", "Failed"]) "The Pod has ended"
  pvc <- get reader worker namespace ("/api/v1/namespaces/" <> podNamespace <> "/persistentvolumeclaims/" <> claimName) >>= require "The claim"
  must
    ( txt pvc ["metadata", "uid"] == txt pv ["spec", "claimRef", "uid"]
        && txt pvc ["spec", "volumeName"] == volume
        && txt pvc ["status", "phase"] == "Bound"
    )
    "The claim is not bound to the volume"
  let uses =
        [ at v ["persistentVolumeClaim", "readOnly"] == Bool True
        | v <- list (at pod ["spec", "volumes"]),
          txt v ["persistentVolumeClaim", "claimName"] == claimName
            || (at v ["ephemeral"] /= Null && podName <> "-" <> txt v ["name"] == claimName && owned pvc)
        ]
      owned claim = or [txt o ["uid"] == uid && at o ["controller"] == Bool True | o <- list (at claim ["metadata", "ownerReferences"])]
      context = ["spec", "securityContext"]
      readonly = and uses || at pv ["spec", "csi", "readOnly"] == Bool True
      writer = settings.fsGroupPolicy == "File" || (settings.fsGroupPolicy == "ReadWriteOnceWithFSType" && txt pv ["spec", "csi", "fsType"] /= "" && String "ReadWriteOnce" `elem` list (at pv ["spec", "accessModes"]))
      group = case fromJSON (at pod (context ++ ["fsGroup"])) of
        Success (Just g) | writer && not readonly -> Just (g, txt pod (context ++ ["fsGroupChangePolicy"]) == "OnRootMismatch")
        _ -> Nothing
  must (not (null uses)) "The Pod does not use the claim"
  pure Claimed {object = pod, isolated = at pod ["spec", "hostUsers"] == Bool False, readonly, group}

-- Whether the volume is no longer attached to this Node. The Node authorizer
-- forbids an attachment that does not exist like any foreign one, so the
-- list that the attach controller keeps in the Node's status decides.
detached :: Reader -> Worker -> Fd -> Text -> Text -> IO Bool
detached reader worker namespace handle attachment = do
  (code, _) <- fetch reader worker namespace ("/apis/storage.k8s.io/v1/volumeattachments/" <> attachment)
  if code `notElem` [403, 404]
    then pure False
    else do
      node <- get reader worker namespace ("/api/v1/nodes/" <> worker.node) >>= require "The Node"
      let names = [txt v ["name"] | v <- list (at node ["status", "volumesAttached"])]
      pure (txt node ["metadata", "name"] == worker.node && ("kubernetes.io/csi/" <> reader.settings.driver <> "^" <> handle) `notElem` names)
