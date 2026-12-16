-- Runs the real plugin with the host's own configuration.
module Plugin (Settings (..), Call (..), run, usable) where

import Control.Concurrent.Async (wait, withAsync)
import Control.Exception (bracket)
import Control.Monad (unless, void)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (intercalate)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Decision (Command (..))
import GHC.Generics (Generic)
import IDR.Common.File (readOptionalFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose)
import System.IO.Error (catchIOError, isResourceVanishedError)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process
import System.Timeout (timeout)
import Wire

data Settings = Settings
  { plugin :: FilePath,
    -- Where the plugin finds an IPAM plugin that it delegates to.
    pluginDirectories :: [FilePath],
    -- The agent's network configuration.
    configuration :: FilePath,
    pins :: FilePath
  }
  deriving (Generic)

instance FromJSON Settings

data Call
  = Simple Text
  | -- The result of the addition goes along with a check.
    On Command Attachment (Maybe FilePath) (Maybe Value)

-- Kubelet gives up on a sandbox after four minutes.
limit :: Int
limit = 120

run :: Settings -> Call -> IO Reply
run settings call = do
  config <- readOptionalFile settings.configuration
  case maybe (Left "the agent has not written its network configuration") (\b -> eitherDecodeStrict' b >>= parseEither (input call)) config of
    Right json -> execute settings call json
    -- Cilium deletes by sandbox ID and needs no settings for it.
    Left _ | On Delete _ _ _ <- call -> execute settings call fallback
    Left reason -> pure (tryAgain reason)
  where
    fallback = object ["cniVersion" .= ("1.0.0" :: Text), "name" .= ("cilium" :: Text), "type" .= ("cilium-cni" :: Text)]

-- What a runtime derives from a network configuration list for its first
-- plugin.
input :: Call -> Value -> Parser Value
input call = withObject "network configuration" $ \list -> do
  plugins <- list .: "plugins"
  names <- traverse (.: "type") plugins
  case (names :: [Text], plugins) of
    ("cilium-cni" : others, own : _) | "cilium-cni" `notElem` others -> do
      version <- list .: "cniVersion"
      name <- list .: "name"
      pure . Object $
        KM.fromList (["cniVersion" .= (version :: Value), "name" .= (name :: Value)] ++ previous) <> KM.delete "capabilities" own
    _ -> fail "Cilium must be the first plugin of the network"
  where
    previous = case call of
      On _ _ _ (Just result) -> ["prevResult" .= result]
      _ -> []

usable :: ByteString -> Either String ()
usable bytes = void (eitherDecodeStrict' bytes >>= parseEither (input (Simple "STATUS")))

execute :: Settings -> Call -> Value -> IO Reply
execute settings call json =
  timeout (limit * 1000000) (feed spec (BL.toStrict (encode json))) >>= \case
    Nothing -> pure (tryAgain ("no answer from Cilium within " ++ show limit ++ " seconds"))
    Just (code, out) -> pure (Reply (status code) (TE.decodeUtf8Lenient out))
  where
    status = \case
      ExitSuccess -> 0
      ExitFailure n -> n
    spec =
      (proc settings.plugin [])
        { env = Just (("CNI_PATH", intercalate ":" settings.pluginDirectories) : ("PATH", "") : variables call),
          std_in = CreatePipe,
          std_out = CreatePipe,
          close_fds = True
        }
    variables = \case
      Simple command -> [("CNI_COMMAND", T.unpack command)]
      On command a path _ ->
        [ ("CNI_COMMAND", case command of Add -> "ADD"; Check -> "CHECK"; Delete -> "DEL"),
          ("CNI_CONTAINERID", T.unpack (sandboxText a.sandbox)),
          ("CNI_IFNAME", T.unpack (interfaceText a.interface)),
          -- A path that does not exist stands for a namespace that is gone.
          ("CNI_NETNS", maybe (settings.pins </> "gone") id path),
          ( "CNI_ARGS",
            intercalate ";" $
              "IgnoreUnknown=1"
                : [ key ++ "=" ++ T.unpack value
                  | (key, value) <-
                      [ ("K8S_POD_NAMESPACE", a.pod.namespace),
                        ("K8S_POD_NAME", a.pod.name),
                        ("K8S_POD_INFRA_CONTAINER_ID", sandboxText a.sandbox),
                        ("K8S_POD_UID", a.pod.uid)
                      ],
                    not (T.null value)
                  ]
          )
        ]

-- The plugin logs to the journal. An interrupted caller kills and reaps it.
feed :: CreateProcess -> ByteString -> IO (ExitCode, ByteString)
feed spec json = bracket (createProcess spec) stop $ \case
  (Just stdin', Just out, _, child) -> withAsync (BS.hGetContents out) $ \output -> do
    let gone e = unless (isResourceVanishedError e) (ioError e)
    (BS.hPut stdin' json >> hClose stdin') `catchIOError` gone
    code <- waitForProcess child
    (,) code <$> wait output
  _ -> fail "No pipes for the plugin"
  where
    stop (stdin', out, _, child) = do
      getPid child >>= mapM_ (signalProcess sigKILL)
      void (waitForProcess child)
      mapM_ (mapM_ (\h -> hClose h `catchIOError` const (pure ()))) [stdin', out]
