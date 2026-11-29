-- A SIP gateway's rtpengine launcher.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Common.Log (describe)
import IDR.Sip.Rtpengine (reload, run, stop)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)

main :: IO ()
main =
  reported $
    getArgs >>= \arguments -> case arguments of
      ["run", directory, executable] -> run directory executable
      ["reload", _, executable] -> reload executable
      ["stop"] -> stop
      _ -> die "Usage: idr-sip-rtpengine run DIRECTORY EXECUTABLE | reload DIRECTORY EXECUTABLE | stop"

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
