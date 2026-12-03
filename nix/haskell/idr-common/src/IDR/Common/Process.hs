-- Children get no descriptors beyond stdio, so none holds the caller's
-- sockets or files.
module IDR.Common.Process
  ( ChildStderr (..),
    readProcessBytes,
    filterBytes,
    callChild,
    readChild,
    tryChild,
    limitDescriptors,
  )
where

import Control.Concurrent.Async (wait, withAsync)
import Control.Exception (bracket, bracketOnError, finally, mask_)
import Control.Monad (unless, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (catMaybes)
import System.Exit (ExitCode (..))
import System.IO (hClose)
import System.IO.Error (catchIOError, isDoesNotExistError, isResourceVanishedError)
import System.Posix.Resource
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process

data ChildStderr = InheritStderr | CloseStderr deriving (Eq)

-- The child gets no stdin. A cancelled caller kills and reaps it, even one
-- that stalled in NSS.
readProcessBytes :: ChildStderr -> FilePath -> [String] -> IO (ExitCode, ByteString)
readProcessBytes errors program args =
  bracketOnError (createProcess spec) abort $ \(_, out, _, child) -> do
    output <- maybe (fail ("No output pipe for " ++ program)) BS.hGetContents out
    -- The wait itself is interruptible. Once it reaps the child, let
    -- process record the exit status before cancellation can run cleanup.
    status <- mask_ (waitForProcess child)
    pure (status, output)
  where
    -- The caller is already unwinding. Preserve its exception even if a
    -- child exited during cancellation or closing its output also fails.
    abort (_, out, _, child) =
      (killAndReap child `finally` mapM_ hClose out) `catchIOError` const (pure ())
    killAndReap child = do
      let kill pid = signalProcess sigKILL pid `catchIOError` \e ->
            unless (isDoesNotExistError e) (ioError e)
      getPid child >>= mapM_ kill
      void (waitForProcess child)
    spec =
      (closed program args)
        { std_in = NoStream,
          std_out = CreatePipe,
          std_err = if errors == CloseStderr then NoStream else Inherit
        }

-- Feeds the child's standard input, which may hold a secret, and returns its
-- status and both outputs, read while it runs. A child may exit without
-- reading all of its input. A cancelled caller kills and reaps it.
filterBytes :: FilePath -> [String] -> ByteString -> IO (ExitCode, ByteString, ByteString)
filterBytes program args input =
  bracket (createProcess spec) kill $ \(stdin', out, err, child) -> do
    let pipe = maybe (fail ("No pipe for " ++ program)) pure
    (feed, output, errors) <- (,,) <$> pipe stdin' <*> pipe out <*> pipe err
    withAsync (BS.hGetContents output) $ \outputs ->
      withAsync (BS.hGetContents errors) $ \messages -> do
        BS.hPut feed input `catchIOError` \e -> unless (isResourceVanishedError e) (ioError e)
        hClose feed `catchIOError` \e -> unless (isResourceVanishedError e) (ioError e)
        status <- waitForProcess child
        (,,) status <$> wait outputs <*> wait messages
  where
    kill (stdin', out, err, child) = do
      getPid child >>= mapM_ (signalProcess sigKILL)
      _ <- waitForProcess child
      mapM_ hClose (catMaybes [stdin', out, err])
    spec = (closed program args) {std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe}

-- Fails unless the child succeeds. It writes to the caller's output.
callChild :: FilePath -> [String] -> IO ()
callChild program args = do
  status <- withCreateProcess (closed program args) (\_ _ _ process -> waitForProcess process)
  unless (status == ExitSuccess) $
    fail (unwords (program : args) ++ " failed (" ++ show status ++ ")")

-- The child's standard output; fails unless it succeeds.
readChild :: FilePath -> [String] -> IO String
readChild program args = readCreateProcess (closed program args) ""

-- Feeds the child's standard input and returns its status and both outputs.
tryChild :: FilePath -> [String] -> String -> IO (ExitCode, String, String)
tryChild program args = readCreateProcessWithExitCode (closed program args)

closed :: FilePath -> [String] -> CreateProcess
closed program args = (proc program args) {close_fds = True}

-- Each child closes every descriptor that could be open, one call each. Under
-- a service's limit, which may be a billion, that takes minutes: a program
-- that starts children and needs few descriptors lowers its own limit first.
limitDescriptors :: IO ()
limitDescriptors = do
  limits <- getResourceLimit ResourceOpenFiles
  let soft = case hardLimit limits of
        ResourceLimit hard | hard < 1024 -> ResourceLimit hard
        _ -> ResourceLimit 1024
  setResourceLimit ResourceOpenFiles limits {softLimit = soft}
