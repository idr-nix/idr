{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Cni qualified
import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, tryJust)
import Control.Monad (forM_, guard)
import Data.ByteString qualified as B
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Host qualified
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (readJson)
import Manager qualified
import Protocol
import Settings
import System.Directory (doesFileExist)
import System.Environment (getArgs, getEnv, getProgName)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((<.>), (</>))
import System.IO.Error (isDoesNotExistError)

main :: IO ()
main = do
  name <- getProgName
  arguments <- getArgs
  case (name, arguments) of
    ("idr-pod-mesh-cni", []) -> Cni.main
    (_, ["host", settings]) -> readJson settings >>= Host.main
    (_, ["manager", settings, state]) -> readJson settings >>= \s -> Manager.main s state
    (_, ["credentials", settings]) -> readJson settings >>= credentials
    (_, ["certify", settings, template, generation]) -> readJson settings >>= \s -> certify s (T.pack template) (T.pack generation)
    _ -> fail "Usage: idr-pod-mesh host | manager | credentials | certify SETTINGS ..."

controlSocket :: Settings -> FilePath
controlSocket settings = settings.run </> "manager/control.sock"

-- Runs in the deployment. Systemd supplies the values as they are now.
credentials :: Settings -> IO ()
credentials settings = do
  directory <- getEnv "CREDENTIALS_DIRECTORY"
  let projected = [(t, c, policy) | (t, template) <- Map.toList settings.templates, (c, policy) <- Map.toList template.credentials, policy.delivery == Projection]
      longest = maximum (0 : [policy.reload.timeoutSeconds | (_, _, policy) <- projected])
  forM_ projected $ \(t, c, policy) -> do
    value <- B.readFile (directory </> T.unpack (t <> "." <> c))
    opened 60 (command 60 (controlSocket settings) (Supply t c policy.generation (Bytes value)) [])
  command (longest + 400) (controlSocket settings) (Settle (longest + 300)) []

-- The manager opens its socket once it has the node's identity, which takes
-- until kubelet's first certificate on a new worker.
opened :: Int -> IO a -> IO a
opened seconds action =
  tryJust (guard . isDoesNotExistError) action >>= \case
    Right value -> pure value
    Left _
      | seconds <= 0 -> fail "The Pod mesh manager has no identity of its node yet. Its journal says what it waits for"
      | otherwise -> threadDelay 1000000 >> opened (seconds - 1) action

-- The drain's capability proof: 0 with the generation, 1 without the
-- capability, 75 when it cannot tell yet.
certify :: Settings -> Text -> Text -> IO ()
certify settings template generation = do
  -- Nothing means that the manager does not have this template.
  answer <- trySync (call 30 (controlSocket settings) (Certify template generation)) :: IO (Either SomeException (Maybe [Text]))
  attached <- maybe (pure False) (\t -> doesFileExist ("/etc/idr-mesh/settings" </> ("idr-template-" ++ T.unpack t.profile) <.> "json")) (Map.lookup template settings.templates)
  case answer of
    Right (Just []) | attached -> T.putStrLn generation
    Right Nothing -> exitWith (ExitFailure 1)
    Right (Just waiting) -> do
      logLine ("Waiting for " ++ T.unpack (T.intercalate ", " (waiting ++ ["mesh template" | not attached])))
      exitWith (ExitFailure 75)
    Left err -> logLine (describe err) >> exitWith (ExitFailure 75)
