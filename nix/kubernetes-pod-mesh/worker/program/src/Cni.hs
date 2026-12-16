{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- The plugin chained after the primary CNI. It changes nothing in the result:
-- Pod addresses and routes stay those of the primary network.
module Cni (main) where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (describe, trySync)
import Protocol
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.Posix.IO (OpenFileFlags (cloexec), OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)

main :: IO ()
main = do
  verb <- fromMaybe "" <$> lookupEnv "CNI_COMMAND"
  input <- BL.getContents
  let config = fromMaybe K.empty (decode input)
      version = fromMaybe (String "1.0.0") (K.lookup "cniVersion" config)
  result <- trySync (run verb config)
  case result of
    Right Nothing -> pure ()
    Right (Just body) -> BL.putStr (encode body)
    Left err -> do
      BL.putStr (encode (object ["cniVersion" .= version, "code" .= (11 :: Int), "msg" .= ("Pod mesh: " <> T.pack (describe err))]))
      exitWith (ExitFailure 1)

run :: String -> Object -> IO (Maybe Value)
run verb config = case verb of
  "VERSION" -> pure (Just (object ["cniVersion" .= ("1.1.0" :: Text), "supportedVersions" .= (["0.4.0", "1.0.0", "1.1.0"] :: [Text])]))
  "ADD" -> do
    previous <- maybe (fail "No result of the primary network") pure (K.lookup "prevResult" config)
    mapM_ (add sockets) (marker config)
    pure (Just previous)
  -- The runtime keeps a sandbox's annotations, so a marked Pod stays one.
  -- The helper knows the attachment from the sandbox ID alone.
  "DEL" -> Nothing <$ when (marker config /= Nothing) (sandboxID >>= \s -> command 80 (sockets </> "del.sock") (Release s) [])
  _ -> pure Nothing
  where
    sockets = case K.lookup "sockets" config of
      Just (String path) -> T.unpack path
      _ -> "/nonexistent"

marker :: Object -> Maybe Text
marker config = case K.lookup "runtimeConfig" config of
  Just (Object runtime)
    | Just (Object annotations) <- K.lookup "io.kubernetes.cri.pod-annotations" runtime,
      Just (String value) <- K.lookup "idr.io/pod-mesh" annotations ->
        Just value
  _ -> Nothing

sandboxID :: IO Text
sandboxID = T.pack <$> environment "CNI_CONTAINERID"

environment :: String -> IO String
environment name = lookupEnv name >>= maybe (fail ("Missing " ++ name)) pure

add :: FilePath -> Text -> IO ()
add sockets value = do
  sandbox <- sandboxID
  arguments <- T.splitOn ";" . T.pack . fromMaybe "" <$> lookupEnv "CNI_ARGS"
  let pairs = [(key, T.drop 1 rest) | (key, rest) <- map (T.breakOn "=") arguments]
      argument key = maybe (fail ("Missing CNI argument " ++ T.unpack key)) pure (lookup key pairs)
  request <- Add sandbox <$> argument "K8S_POD_UID" <*> argument "K8S_POD_NAMESPACE" <*> argument "K8S_POD_NAME" <*> pure value
  path <- environment "CNI_NETNS"
  bracket (openFd path ReadOnly defaultFileFlags {cloexec = True}) closeFd $ \netns ->
    command 110 (sockets </> "add.sock") request [netns]
