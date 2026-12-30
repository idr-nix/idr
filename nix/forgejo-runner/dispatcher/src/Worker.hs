module Worker (worker, notify) where

import Control.Concurrent.Async (link, race, wait, withAsync)
import Control.Exception (bracket)
import Control.Monad (forever, unless, void, when)
import Data.Aeson (Object, decodeStrict')
import Data.ByteString.Char8 qualified as B
import Data.List (stripPrefix)
import Data.Maybe (isNothing)
import IDR.Common.Process (limitDescriptors)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), Socket, SocketType (SeqPacket), accept, bind, close, connect, defaultProtocol, listen, socket)
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (createDirectory, setCurrentDirectory)
import System.Environment (setEnv)
import System.Exit (ExitCode (..))
import System.IO (BufferMode (NoBuffering), IOMode (ReadMode), hSetBuffering, stderr, stdin, stdout, withFile)
import System.IO.Error (catchIOError, isDoesNotExistError, isResourceVanishedError)
import System.Posix.Files (setFileCreationMask)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (CreateProcess (close_fds, std_in, std_out), ProcessHandle, StdStream (UseHandle), getPid, proc, terminateProcess, waitForProcess, withCreateProcess)
import System.Timeout (timeout)

-- Each socket-activated worker has its own private /tmp. Only job.json
-- travels to the execution environment, never the supervisor connection.
endpoint :: SockAddr
endpoint = SockAddrUnix "/tmp/notify"

withChannel :: (Socket -> IO a) -> IO a
withChannel = bracket (socket AF_UNIX SeqPacket defaultProtocol) close

maxId :: Int
maxId = 256

valid :: String -> Bool
valid "started" = True
valid message
  | Just ident <- stripPrefix "accepted " message =
      not (null ident) && length ident <= maxId && all (\c -> c >= ' ' && c <= '~') ident
valid _ = False

notify :: [String] -> IO ()
notify args = do
  message <- case args of
    ["accepted", ident] -> pure ("accepted " ++ ident)
    ["started"] -> pure "started"
    _ -> fail "Invalid notification arguments"
  unless (valid message) $ fail "Invalid executor job ID"
  withChannel $ \peer -> do
    connect peer endpoint
    sendAll peer (B.pack message)
    -- The executor may exit as soon as the callback returns.
    ack <- recv peer 1
    unless (ack == "+") $ fail "Notification was not acknowledged"

emit :: B.ByteString -> IO ()
emit line =
  B.hPutStrLn stdout line `catchIOError` \err ->
    unless (isResourceVanishedError err) (ioError err)

forward :: Socket -> IO ()
forward listener = forever $ bracket (fst <$> accept listener) close $ \peer -> do
  -- Read an extra byte to reject a truncated packet.
  packet <- timeout 5000000 (recv peer (length ("accepted " :: String) + maxId + 1)) `catchIOError` const (pure Nothing)
  case packet of
    Just message | valid (B.unpack message) -> do
      emit message
      sendAll peer "+" `catchIOError` const (pure ())
    _ -> pure ()

supervise :: ProcessHandle -> IO ExitCode
supervise child = withAsync (waitForProcess child) $ \done -> do
  let cancelled = void (B.hGet stdin 1) `catchIOError` const (pure ())
  race (wait done) cancelled >>= \case
    Left status -> pure status
    Right () -> do
      -- Let a remote executor cancel its allocation before systemd
      -- cleans up the local processes left in the unit.
      terminateProcess child
      timeout 15000000 (wait done) >>= \case
        Just status -> pure status
        Nothing -> do
          let kill pid =
                signalProcess sigKILL pid `catchIOError` \err ->
                  unless (isDoesNotExistError err) (ioError err)
          getPid child >>= mapM_ kill
          wait done

worker :: [String] -> IO ()
worker [] = fail "Missing executor command"
worker (program : args) = do
  limitDescriptors
  hSetBuffering stdout NoBuffering
  job <- B.hGetLine stdin
  when (isNothing (decodeStrict' @Object job)) $ fail "Invalid job description"
  void (setFileCreationMask 0o077)
  createDirectory "/tmp/job"
  setCurrentDirectory "/tmp/job"
  setEnv "HOME" "/tmp/job"
  B.writeFile "job.json" job
  status <- withChannel $ \listener -> do
    bind listener endpoint
    listen listener 2
    withAsync (forward listener) $ \events -> do
      link events
      withFile "/dev/null" ReadMode $ \input -> do
        let spec = (proc program args) {std_in = UseHandle input, std_out = UseHandle stderr, close_fds = True}
        withCreateProcess spec $ \_ _ _ -> supervise
  let code = case status of
        ExitSuccess -> 0
        ExitFailure n -> if n < 0 then 128 - n else n
  emit (B.pack ("exit " ++ show code))
