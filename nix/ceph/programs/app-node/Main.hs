-- A machine's programs for a Ceph cluster.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Ceph.Node.Attach (attach, detach)
import IDR.Ceph.Node.Roll (roll, stopRoll)
import IDR.Ceph.Node.Run (await, awaitCurrent, checkClient, daemon, parseNeeds, run, selected, unlock)
import IDR.Common.Log (describe)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)

main :: IO ()
main = reported $ do
  arguments <- getArgs
  case arguments of
    ["run", settings] -> run settings
    ["selected", settings, kind, name] -> selected settings kind name
    ["daemon", settings, kind, name, built, program] -> daemon settings kind name built program
    ["roll", settings] -> roll settings
    ["stop-roll", settings] -> stopRoll settings
    ["unlock", settings, name] -> unlock settings name
    "await" : static : file : entity : rest | Just (needs, program, others) <- parseNeeds rest -> await static file entity needs program others
    ["wait", static, file] -> awaitCurrent static file
    ["check-client", settings] -> checkClient settings
    ["attach", settings] -> attach settings
    ["detach", settings] -> detach settings
    _ -> die "Usage: idr-ceph-node run SETTINGS | selected SETTINGS KIND ID | daemon SETTINGS KIND ID GENERATION PROGRAM | roll SETTINGS | stop-roll SETTINGS | unlock SETTINGS ID | attach SETTINGS | detach SETTINGS | await STATIC FILE ENTITY [key | osds | filesystem NAME | zone REALM ZONE]... -- PROGRAM ARGUMENTS | wait STATIC FILE"

-- A failure as its own message, without the backtrace that GHC attaches.
reported :: IO () -> IO ()
reported action = handle failed $ do
  encoding <- mkTextEncoding "UTF-8//ROUNDTRIP"
  mapM_ ($ encoding) [setLocaleEncoding, setFileSystemEncoding, setForeignEncoding]
  action
  where
    failed failure = case fromException failure of
      Just status -> throwIO (status :: ExitCode)
      Nothing -> die (describe (failure :: SomeException))
