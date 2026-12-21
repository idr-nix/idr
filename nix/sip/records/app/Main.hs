-- A SIP gateway's records of calls.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Common.Log (describe)
import IDR.Sip.Records (capture, finished, record, recover, upload)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)
import Text.Read (readMaybe)

main :: IO ()
main = reported $ do
  arguments <- getArgs
  case arguments of
    ["upload", settings] -> upload settings
    ["record", directory, daemon, config] -> record directory daemon config
    "finished" : directory : file : _ -> finished directory file
    ["recover", directory] -> recover directory
    ["capture", directory, rotation, from, to]
      | Just every <- readMaybe rotation, Just first <- readMaybe from, Just last' <- readMaybe to -> capture directory every first last'
    _ -> die "Usage: idr-sip-records upload SETTINGS | record DIRECTORY DAEMON CONFIG | finished DIRECTORY FILE [ID] | recover DIRECTORY | capture DIRECTORY ROTATION FROM TO"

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
