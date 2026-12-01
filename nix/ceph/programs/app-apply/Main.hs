-- Applies the declared state of a Ceph cluster.
module Main (main) where

import Control.Exception (SomeException, fromException, handle, throwIO)
import GHC.IO.Encoding (mkTextEncoding, setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import IDR.Ceph.Apply.Run (run)
import IDR.Common.Log (describe)
import System.Environment (getArgs)
import System.Exit (ExitCode, die)

main :: IO ()
main = handle failed $ do
  encoding <- mkTextEncoding "UTF-8//ROUNDTRIP"
  mapM_ ($ encoding) [setLocaleEncoding, setFileSystemEncoding, setForeignEncoding]
  arguments <- getArgs
  case arguments of
    [declared] -> run declared
    _ -> die "Usage: idr-ceph-apply CLUSTER"
  where
    failed failure = case fromException failure of
      Just status -> throwIO (status :: ExitCode)
      Nothing -> die (describe (failure :: SomeException))
