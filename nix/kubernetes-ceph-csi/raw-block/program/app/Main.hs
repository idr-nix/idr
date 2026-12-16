-- Kubelet holds each raw block volume open through a loop device that it
-- makes with losetup. Loop devices belong to the whole machine, so a worker
-- gets none. Its losetup asks this program on the host instead.
module Main (main) where

import Control.Exception (SomeException, bracket, fromException, onException, throwIO, try)
import Control.Monad (filterM, forM, unless, when)
import Data.Aeson (FromJSON, eitherDecodeFileStrict)
import Data.ByteString.Char8 qualified as B
import Data.Char (isDigit)
import Data.List (isInfixOf, isPrefixOf, nub, stripPrefix)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.Log (describe, logLine)
import IDR.Common.Process (readChild)
import Linux
import MAlonzo.Code.ForeignPolicy qualified as Policy
import Network.Socket
import Network.Socket.ByteString (recvMsg, sendAll, sendMsg)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.FilePath (splitSearchPath, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Posix.Files (fileAccess, fileExist, readSymbolicLink)
import System.Posix.IO (OpenFileFlags (cloexec), OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd, stdInput)
import System.Posix.Types (Fd)
import System.Timeout (timeout)
import Text.Read (readMaybe)
import Volume (verify)
import Volume qualified

data Config = Config
  { -- Marks the loop devices of this worker.
    tag :: Text,
    kubelet :: String,
    cgroup :: String,
    slice :: String,
    socket :: FilePath,
    losetup :: FilePath,
    root :: FilePath,
    drivers :: [Text]
  }
  deriving (Generic, FromJSON)

data Request
  = Attach
  | Detach Int
  | -- Kubelet's mounts end with its process. It cannot recognise the loop
    -- devices of an earlier one, which would keep their images mapped.
    Release
  | Probe
  | Released

encode :: Request -> B.ByteString
encode = \case
  Attach -> B.pack "attach"
  Detach n -> B.pack ("detach " ++ show n)
  Release -> B.pack "release"
  Probe -> B.pack "probe"
  Released -> B.pack "released"

decode :: B.ByteString -> Maybe Request
decode payload = case words (B.unpack payload) of
  ["attach"] -> Just Attach
  ["detach", n] | all isDigit n, length n < 8 -> Detach <$> readMaybe n
  ["release"] -> Just Release
  ["probe"] -> Just Probe
  ["released"] -> Just Released
  _ -> Nothing

main :: IO ()
main = do
  args <- getArgs
  -- What the capability test could not find out is not an answer.
  let status = if take 1 args == ["capability"] then 75 else 1
      failed e = case fromException e of
        Just code -> throwIO (code :: ExitCode)
        Nothing -> hPutStrLn stderr (message e) >> exitWith (ExitFailure status)
  try (command args) >>= either failed pure

message :: SomeException -> String
message e = case fromException e of
  Just reason | isUserError reason -> ioeGetErrorString reason
  _ -> describe e

command :: [String] -> IO ()
command = \case
  ["serve", file] -> settings file >>= serve
  ["losetup", path, "-f", device] ->
    bracket (openFd device ReadOnly defaultFileFlags {cloexec = True}) closeFd $ \fd -> request path Attach [fd]
  ["losetup", path, "-d", device]
    | Just digits <- stripPrefix "/dev/loop" device,
      Just asked@(Detach _) <- decode (B.pack ("detach " ++ digits)) ->
        request path asked []
  "losetup" : _ -> fail "Only losetup -f DEVICE and losetup -d LOOP are supported"
  ["release", path] -> request path Release []
  ["capability", file] -> settings file >>= capability
  ["released", file] -> settings file >>= \cfg -> request cfg.socket Released []
  _ -> fail "Expected serve, losetup, release, capability or released"

settings :: FilePath -> IO Config
settings file = eitherDecodeFileStrict file >>= either fail pure

-- Client

request :: FilePath -> Request -> [Fd] -> IO ()
request path asked fds = do
  answer <- timeout 70000000 $ bracket (Network.Socket.socket AF_UNIX SeqPacket defaultProtocol) close $ \sock -> do
    connect sock (SockAddrUnix path)
    _ <- sendMsg sock (SockAddrUnix "") [encode asked] [encodeCmsg fds | not (null fds)] mempty
    (_, reply, _, _) <- recvMsg sock 4096 0 mempty
    pure reply
  case answer of
    Just reply | reply == B.pack "ok" -> pure ()
    Just reply | not (B.null reply) -> fail (B.unpack reply)
    _ -> fail "The raw block helper gave no answer"

-- Helper

serve :: Config -> IO ()
serve cfg = bracket (mkSocket (fromIntegral stdInput)) close $ \sock -> do
  start <- getMonotonicTime
  (_, payload, controls, _) <- recvMsg sock 64 64 mempty
  let fds = concat (mapMaybe decodeCmsg controls) :: [Fd]
      asked = B.unpack payload
  result <- try $ bracket (pure fds) (mapM_ closeFd) $ \_ -> withPeer sock $ \peer ->
    case (decode payload, fds) of
      (Just Probe, []) -> probe
      (Just Released, []) -> released cfg
      (Just Attach, [fd]) -> authorized cfg peer >> attachVolume cfg peer fd
      (Just (Detach n), []) -> authorized cfg peer >> detachLoop cfg n
      (Just Release, []) -> authorized cfg peer >> releaseAll cfg
      _ -> fail "Invalid request"
  end <- getMonotonicTime
  let record outcome = logLine (unwords [asked, outcome, "duration_ms=" ++ show (round ((end - start) * 1000) :: Int)])
  case result of
    Right detail -> do
      unless (null detail) (record detail)
      sendAll sock (B.pack "ok")
    Left (e :: SomeException) -> do
      record ("failed: " ++ message e)
      sendAll sock (B.take 4000 (B.pack (message e)))
      exitWith (ExitFailure 1)

-- Every container of the worker is outside kubelet's own cgroup.
authorized :: Config -> Peer -> IO ()
authorized cfg peer = do
  group <- B.readFile (peerPath peer "cgroup")
  user <- readSymbolicLink (peerPath peer "ns/user")
  host <- readSymbolicLink "/proc/self/ns/user"
  unless (B.lines group `elem` [[B.pack ("0::" ++ cfg.cgroup ++ child)] | child <- ["", "/.control"]] && user == host) $
    fail ("The caller is not " ++ cfg.kubelet)
  present peer

own :: Config -> Loop -> Bool
own cfg loop = loop.tag == TE.encodeUtf8 cfg.tag

attachVolume :: Config -> Peer -> Fd -> IO String
attachVolume cfg peer fd = withControl $ \control -> do
  volume <- verify cfg.root cfg.drivers peer fd
  holders <- filter ((== Volume.number volume) . (.holds)) <$> loops control
  let create = do
        loop <- attach control (TE.encodeUtf8 cfg.tag) fd
        -- The next kubelet releases what it finds. Once the caller is gone
        -- that may have happened already.
        flip onException (clear control loop) $ do
          unless (own cfg loop && loop.holds == Volume.number volume && loop.backing == Volume.path volume) (fail "The new loop device does not match the volume")
          present peer
        pure (Volume.summary volume ++ " loop=" ++ show loop.number)
  Policy.plan
    () -- The proof keeps its type arguments.
    ()
    (own cfg)
    ((== Volume.path volume) . (.backing))
    (fail ("Another user on this machine holds the image: " ++ Volume.summary volume))
    (pure (Volume.summary volume ++ " already attached"))
    create
    holders

detachLoop :: Config -> Int -> IO String
detachLoop cfg n = withControl $ \control -> do
  found <- filter ((== n) . (.number)) <$> loops control
  let mine = Policy.clearing () (own cfg) found
  when (length mine /= length found) (fail "The loop device belongs to another user")
  left <- filterM (fmap not . clear control) mine
  unless (null left) (fail "The loop device is still open elsewhere")
  pure (unwords (map (("path=" ++) . (.backing)) mine))

releaseAll :: Config -> IO String
releaseAll cfg = withControl $ \control -> do
  mine <- Policy.clearing () (own cfg) <$> loops control
  -- The kernel finishes a delayed one by itself. Do not hold up kubelet.
  states <- forM mine $ \loop -> do
    done <- clear control loop
    pure (show loop.number ++ if done then "" else "(pending)")
  pure (if null states then "" else "loops=" ++ unwords states)

probe :: IO String
probe = withControl $ \control -> "" <$ loops control

-- Check under the same device lock as attach. The drain process has no
-- access to the host's loop devices.
released :: Config -> IO String
released cfg = do
  mine <- withControl (fmap (Policy.clearing () (own cfg)) . loops)
  unless (null mine) $ fail ("Loop devices still hold raw block volumes: " ++ unwords (map (show . (.number)) mine))
  pure ""

-- Exit status 1 withdraws the capability, 75 leaves it alone.
capability :: Config -> IO ()
capability cfg = do
  states <- properties cfg.kubelet ["ActiveState", "MainPID", "ControlGroup"]
  case states of
    ["active", pid, group] | pid /= "0" -> do
      environment <- B.split '\0' <$> B.readFile ("/proc" </> pid </> "environ")
      users <- mapM (readSymbolicLink . (\p -> "/proc" </> p </> "ns/user")) [pid, "1"]
      let search = concatMap (splitSearchPath . B.unpack) (mapMaybe (B.stripPrefix (B.pack "PATH=")) environment)
      programs <- filterM (\f -> fileExist f >>= \e -> if e then fileAccess f False False True else pure False) (map (</> "losetup") search)
      policy <- lines <$> readChild "systemctl" ["show", "--property=DevicePolicy,DeviceAllow", "--", cfg.slice]
      let allowed = mapMaybe (stripPrefix "DeviceAllow=") policy
      reject "Kubelet runs in another cgroup" (group /= cfg.cgroup)
      reject "Kubelet runs in its own user namespace" (length (nub users) /= 1)
      reject "Kubelet does not use the raw block losetup" (take 1 programs /= [cfg.losetup])
      reject "The worker slice does not close its devices" ("DevicePolicy=closed" `notElem` policy)
      reject "The worker slice lacks RBD devices" ("block-rbd rwm" `notElem` allowed)
      reject "The worker slice may open loop or mapper devices" (any shared allowed)
      request cfg.socket Probe []
      putStrLn "v1"
    _ -> exitWith (ExitFailure 75)
  where
    reject reason bad = when bad (hPutStrLn stderr reason >> exitWith (ExitFailure 1))
    shared entry =
      any (`isInfixOf` entry) ["loop", "mapper", "/dev/dm-"]
        || any (`isPrefixOf` entry) ["block-* ", "char-* ", "char-misc ", "/dev/block/7:"]

properties :: String -> [String] -> IO [String]
properties unit keys = do
  output <- lines <$> readChild "systemctl" ["show", "--property=" ++ foldr1 (\a b -> a ++ "," ++ b) keys, "--", unit]
  forM keys $ \key -> case mapMaybe (stripPrefix (key ++ "=")) output of
    [value] -> pure value
    _ -> throwIO (userError ("Missing " ++ key ++ " of " ++ unit))
