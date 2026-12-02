-- A coturn gateway's supervisor.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import Control.Monad (when)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Common.Log (describe)
import IDR.Common.Process (limitDescriptors)
import IDR.Coturn.Supervisor.Run (reload, run, stopGateway)
import IDR.Coturn.Supervisor.Secrets (secrets, stage)
import IDR.Coturn.Supervisor.Switch (switch)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)

main :: IO ()
main = reported $ do
  arguments <- getArgs
  -- turnserver keeps the service's limit of descriptors. The child that
  -- stages secrets closes every descriptor that could be open, which a low
  -- limit keeps short.
  when (take 1 arguments == ["secrets"]) limitDescriptors
  case arguments of
    ["run", directory] -> run directory
    ["reload", directory] -> reload directory
    ["stop", _] -> stopGateway
    ["switch", directory, runtime] -> switch directory runtime
    ["secrets", directory] -> secrets directory
    ["stage"] -> stage
    _ -> die "Usage: idr-coturn run DIRECTORY | reload DIRECTORY | stop DIRECTORY | switch DIRECTORY RUNTIME | secrets DIRECTORY"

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
