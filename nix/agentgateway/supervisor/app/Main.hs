-- Runs agentgateway for a service, applying changes without a gap.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import Control.Monad (unless)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Agentgateway.Supervisor.Commands
import IDR.Agentgateway.Supervisor.Run (run)
import IDR.Agentgateway.Supervisor.Runtime (runtime)
import IDR.Common.Log (describe)
import IDR.Common.Process (limitDescriptors)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)

main :: IO ()
main = reported $ do
  arguments <- getArgs
  -- agentgateway keeps the service's limit of descriptors; the other
  -- commands' children close every descriptor that could be open, which a low
  -- limit keeps short.
  unless (take 1 arguments == ["run"]) limitDescriptors
  case arguments of
    ["pin", pointer, link] -> pin pointer link
    ["run"] -> runtime >>= run
    ["prepare", generation] -> runtime >>= (`prepare` generation)
    ["started"] -> runtime >>= started
    ["reload", generation] -> runtime >>= (`reload` generation)
    ["secrets", generation] -> runtime >>= (`secrets` generation)
    ["stage"] -> runtime >>= stage
    _ -> die "Usage: idr-agentgateway-supervisor pin FILE LINK | run | prepare DIRECTORY | started | reload DIRECTORY | secrets DIRECTORY"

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
