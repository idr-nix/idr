module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (filterM, unless, when)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing)
import Drain qualified
import Foreign.C.Error (throwErrno)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Array (withArray0)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (Ptr, nullPtr)
import IDR.Common.Log (describe, logLine, trySync)
import Kernel
import Mounts
import Network.Socket qualified as N
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (setCurrentDirectory)
import System.Environment (getArgs, getExecutablePath)
import System.Exit (ExitCode (..), exitWith)
import System.IO.Error (catchIOError)
import System.Posix.Files (readSymbolicLink)
import System.Posix.IO (closeFd)
import System.Posix.Process (exitImmediately, forkProcess, getProcessStatus)
import System.Posix.Types (ProcessID)
import System.Timeout (timeout)

foreign import ccall unsafe "execvp" exec :: CString -> Ptr CString -> IO CInt

request :: String -> IO ()
request flags = go (300 :: Int)
  where
    go attempts =
      bracket (N.socket N.AF_UNIX N.Stream N.defaultProtocol) N.close ask >>= \case
        "1" -> pure ()
        -- A switch loads the incoming commands before its apply step retires
        -- the outgoing listener.
        "v" | attempts > 0 -> threadDelay 100000 >> go (attempts - 1)
        _ -> fail "Mount attachment failed"
    ask s = do
      N.connect s (N.SockAddrUnix socketPath)
      -- That listener may have answered and hung up already.
      sendAll s kind `catchIOError` const (pure ())
      recv s 1 `catchIOError` const (pure "")
    kind = case flags of
      'm' : _ -> "m"
      's' : _ -> "s"
      _ -> "h"

launch :: String -> String -> String -> [String] -> IO ()
launch flags cwd program args = do
  when ('+' `elem` flags) newNamespace
  request flags
  case cwd of
    "-" -> pure ()
    '-' : dir -> setCurrentDirectory dir `catchIOError` const (pure ())
    dir -> setCurrentDirectory dir
  let argv = if '@' `elem` flags then args else program : args
  withCString program $ \p -> withMany withCString argv $ \strings -> withArray0 nullPtr strings $ \values -> do
    _ <- exec p values
    throwErrno program

serve :: FilePath -> N.Socket -> N.Socket -> IO ProcessID
serve path server client = bracket (N.withFdSocket client peerPidfd) closeFd $ \peer -> do
  pid <- processId peer
  program <- getExecutablePath
  executable <- readSymbolicLink ("/proc/" ++ pid ++ "/exe")
  unless (program == executable) (sendAll client "v" >> fail "Mount client of another version")
  unit <- caller pid
  withNamespace ("/proc/" ++ pid ++ "/ns/mnt") $ \ns -> do
    current <- processId peer
    unless (current == pid) (fail "Caller exited")
    plan <- load path
    unless (M.member unit plan) (fail "No mounts declared for caller")
    command <-
      timeout 1000000 (recv client 1) >>= \case
        Just "h" -> pure Hook
        Just "s" -> pure Shutdown
        Just "m" -> pure Main
        _ -> fail "Missing command kind"
    forkProcess $ do
      N.close server
      result <- trySync $ do
        attach plan unit pid command ns
        sendAll client "1"
      either (logLine . describe) pure result
      exitImmediately ExitSuccess

listen :: FilePath -> IO ()
listen path = do
  N.setNonBlockIfNeeded 3
  server <- N.mkSocket 3
  let running pid = isNothing <$> getProcessStatus False False pid
      loop pending = do
        incoming <- timeout 10000000 (N.accept server)
        active <- filterM running pending
        case incoming of
          Nothing -> unless (null active) (loop active)
          Just (client, _) -> do
            result <- trySync (bracket (pure client) N.close (serve path server))
            case result of
              Left e -> logLine (describe e) >> loop active
              Right pid -> loop (pid : active)
  loop []

main :: IO ()
main = do
  result <-
    trySync $
      getArgs >>= \case
        "exec" : flags : cwd : program : args -> launch flags cwd program args
        ["serve", path] -> listen path
        ["check", path] -> load path >>= preflight
        "verify" : inventory : units -> Drain.verifyUnits inventory units
        ["drain", previous, incoming, mounts] -> load mounts >>= Drain.preflight previous incoming
        ["apply", path] -> load path >>= reconcile
        ["release", key] -> release key
        _ -> fail "Expected exec, serve, check, verify, drain, apply or release"
  case result of
    Left e -> logLine (describe e) >> exitWith (ExitFailure 255)
    Right () -> pure ()
