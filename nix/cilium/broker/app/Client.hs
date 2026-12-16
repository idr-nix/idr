-- The CNI plugin that the worker's runtime runs in place of Cilium's. It
-- holds no authority: it hands the Pod's network namespace to the broker and
-- prints the broker's answer.
module Main (main) where

import Control.Exception (bracket, throwIO)
import Control.Monad (guard, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import IDR.Common.File (optionalFile)
import IDR.Common.Log (describe, trySync)
import Kernel
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (SeqPacket), close, connect, defaultProtocol, socket)
import System.Environment (getArgs, getEnvironment)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.FilePath (takeFileName)
import System.Posix.IO (OpenFileFlags (cloexec, nonBlock), OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import System.Timeout (timeout)
import Wire

main :: IO ()
main = do
  server <-
    getArgs >>= \case
      [] -> pure "/run/cilium/cni.sock"
      _ -> fail "This is a CNI plugin. Its runtime sets CNI_COMMAND."
  -- The broker uses the host's configuration. A runtime still writes its own.
  _ <- BS.getContents
  variables <- Map.fromList . map (\(k, v) -> (T.pack k, T.pack v)) <$> getEnvironment
  let get name = Map.findWithDefault "" name variables
      command = get "CNI_COMMAND"
      pod = Map.fromList [(k, T.drop 1 v) | (k, v) <- T.breakOn "=" <$> T.splitOn ";" (get "CNI_ARGS")]
      argument name = Map.findWithDefault "" name pod
      path = if command `elem` ["VERSION", "STATUS"] then "" else get "CNI_NETNS"
      request :: Maybe Fd -> Value
      request fd =
        object $
          ["version" .= (1 :: Int), "command" .= command]
            ++ if command `elem` ["VERSION", "STATUS"]
              then []
              else
                [ "sandbox" .= get "CNI_CONTAINERID",
                  "interface" .= get "CNI_IFNAME",
                  "pod"
                    .= object
                      [ "namespace" .= argument "K8S_POD_NAMESPACE",
                        "name" .= argument "K8S_POD_NAME",
                        "uid" .= argument "K8S_POD_UID"
                      ],
                  "network" .= (takeFileName (T.unpack path) <$ fd)
                ]
  answer <- trySync . bracket (openNamespace command (T.unpack path)) (mapM_ closeFd) $ \fd ->
    bracket (socket AF_UNIX SeqPacket defaultProtocol) close $ \sock -> do
      connect sock (SockAddrUnix server)
      send sock (BL.toStrict (encode (request fd))) fd
      -- Longer than the broker lets Cilium run twice. Kubelet stops waiting
      -- for a sandbox after four minutes.
      reply <- timeout 250000000 (bracket (receive sock) (mapM_ closeFd . snd) (pure . fst))
      case reply of
        Nothing -> throwIO (Refusal "no answer in time")
        Just bytes -> either (const (throwIO (Refusal "the broker stopped"))) pure (eitherDecodeStrict' bytes)
  let reply = either (tryAgain . describe) id answer
  TIO.putStr (if reply.status == 0 && command == "ADD" then restore path reply.output else reply.output)
  when (reply.status /= 0) $ exitWith (ExitFailure reply.status)

-- A namespace that is gone leaves no file, or an empty one once nothing is
-- mounted there. A deletion needs none.
openNamespace :: Text -> FilePath -> IO (Maybe Fd)
openNamespace _ "" = pure Nothing
openNamespace command path =
  optionalFile (openFd path ReadOnly defaultFileFlags {cloexec = True, nonBlock = True}) >>= \case
    Nothing -> pure Nothing
    Just fd -> do
      network <- isNamespace Network fd
      if network || command /= "DEL" then pure (Just fd) else Nothing <$ closeFd fd

-- The broker's result names the namespace by the broker's own path.
restore :: Text -> Text -> Text
restore path result = maybe result id $ do
  Object top <- decodeStrictText result
  Array interfaces <- KM.lookup "interfaces" top
  let local = \case
        Object i | isJust (sandboxed i) -> Object (KM.insert "sandbox" (String path) i)
        other -> other
      sandboxed i = do
        String s <- KM.lookup "sandbox" i
        guard (not (T.null s))
  pure . TE.decodeUtf8 . BL.toStrict . encode $ KM.insert "interfaces" (Array (local <$> interfaces)) top
