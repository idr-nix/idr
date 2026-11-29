-- Runs Envoy for a service, applying changes without stopping it.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import Control.Monad (unless)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Common.Log (describe)
import IDR.Common.Process (limitDescriptors)
import IDR.Envoy.Supervisor.Commands
import IDR.Envoy.Supervisor.Run (run)
import IDR.Envoy.Supervisor.Runtime (runtime)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)
import Text.Read (readMaybe)

main :: IO ()
main = reported $ do
  arguments <- getArgs
  -- Envoy keeps the service's limit of descriptors; the other commands'
  -- children close every descriptor that could be open, which a low limit
  -- keeps short.
  unless (take 1 arguments == ["run"]) limitDescriptors
  case arguments of
    ["pin", pointer, link] -> pin pointer link
    ["run", generation, base] | Just number <- readMaybe base -> runtime >>= \directory -> run directory generation number
    ["prepare", generation] -> runtime >>= (`prepare` generation)
    ["started"] -> runtime >>= started
    ["reload", generation] -> runtime >>= (`reload` generation)
    ["stop", seconds] | Just number <- readMaybe seconds -> runtime >>= (`stop` number)
    ["metrics", file, service, namespace] -> runtime >>= \directory -> metrics directory file service namespace
    ["prometheus"] -> runtime >>= prometheus
    ["secrets", generation] -> runtime >>= (`secrets` generation)
    ["stage"] -> runtime >>= stage
    _ -> die "Usage: idr-envoy-supervisor pin FILE LINK | run DIRECTORY BASE | prepare DIRECTORY | started | reload DIRECTORY | stop SECONDS | metrics FILE SERVICE NAMESPACE | prometheus | secrets DIRECTORY"

-- A failure as its own message, without the backtrace that GHC attaches.
reported :: IO () -> IO ()
reported action = handle failed $ do
  -- Paths, arguments and what other programs print are UTF-8, whatever the
  -- locale of the service; bytes that are not pass through as they are.
  encoding <- mkTextEncoding "UTF-8//ROUNDTRIP"
  mapM_ ($ encoding) [setLocaleEncoding, setFileSystemEncoding, setForeignEncoding]
  action
  where
    failed failure = case fromException failure of
      Just status -> throwIO (status :: ExitCode)
      Nothing -> die (describe (failure :: SomeException))
