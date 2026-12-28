{-# LANGUAGE DeriveAnyClass #-}

-- The Bitwarden CLI, for what needs the vault's keys. It signs in afresh into
-- a private directory, serves its API on a socket there, and leaves nothing:
-- its state holds the API key in clear text, and it signs itself out after
-- any refused request.
module IDR.Vaultwarden.Cli (Settings (..), Session, withCli, query, change, sync, entries) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, bracketOnError, finally, onException, throwIO)
import Control.Monad (unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BS
import Data.Function (on)
import Data.IORef
import Data.List (nubBy)
import Data.Maybe (isJust, isNothing)
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (trySync)
import IDR.Vaultwarden.Api (Api, Failure (..), countSession, countWrite, credential, credentialFile, parsed)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Client.Internal (socketConnection)
import Network.HTTP.Types (Method, Query)
import Network.Socket qualified as Socket
import System.Directory (removePathForcibly)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO (Handle, IOMode (ReadWriteMode), hClose, withFile)
import System.Posix.Directory (createDirectory)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process
import System.Timeout (timeout)

data Settings = Settings
  { program :: FilePath,
    -- The CLI's own state after choosing the server.
    seed :: FilePath,
    account :: T.Text,
    directory :: FilePath
  }
  deriving (Generic, FromJSON)

data Session = Session {api :: Api, manager :: Http.Manager, server :: ProcessHandle}

-- Opens a session when it is first needed and closes it after the action. A
-- session that could not be opened is not tried again meanwhile.
withCli :: Settings -> Api -> (IO Session -> IO a) -> IO a
withCli settings api use = bracket (newIORef Nothing) (\ref -> readIORef ref >>= mapM_ (mapM_ (close settings))) $ \ref ->
  use $
    readIORef ref >>= \case
      Just opened -> either throwIO pure opened
      Nothing -> do
        opened <- trySync (open settings api)
        writeIORef ref (Just opened)
        either throwIO pure opened

-- What the CLI cannot do says nothing about what the server's API can.
refused :: String -> IO a
refused = throwIO . Refused

open :: Settings -> Api -> IO Session
open settings api = do
  countSession api
  removePathForcibly settings.directory
  createDirectory settings.directory 0o700
  (`onException` removePathForcibly settings.directory) $ do
    file <- privateFile (settings.directory </> "data.json")
    write Atomic (Just 0o600) file =<< BS.readFile settings.seed
    inherited <- getEnvironment
    secret <- credential "client-secret"
    password <- credentialFile "master-password"
    let common = [("HOME", settings.directory), ("BITWARDENCLI_APPDATA_DIR", settings.directory), ("BW_NOINTERACTION", "true")] ++ inherited
        login = [("BW_CLIENTID", "user." ++ T.unpack settings.account), ("BW_CLIENTSECRET", T.unpack secret)]
        socket = settings.directory </> "serve.sock"
    _ <- command "sign in" (login ++ common) ["login", "--apikey", "--quiet"]
    session <- command "unlock the vault" common ["unlock", "--raw", "--passwordfile", password]
    let start = child settings (("BW_SESSION", BS.unpack (BS.strip session)) : common) ["serve", "--hostname", "unix://" ++ socket]
    bracketOnError (withNull $ \null' -> spawn start {std_out = UseHandle null', std_err = UseHandle null'} null') stop $ \server -> do
      manager <-
        Http.newManager
          (Http.managerSetProxy Http.noProxy Http.defaultManagerSettings)
            { Http.managerRawConnection = pure (\_ _ _ -> dial socket),
              Http.managerResponseTimeout = Http.responseTimeoutMicro 60000000,
              Http.managerRetryableException = const False
            }
      let session' = Session api manager server
      ready <- timeout 60000000 (await session')
      when (isNothing ready) (refused "The Bitwarden CLI did not start serving")
      pure session'
  where
    await session = do
      code <- getProcessExitCode session.server
      when (isJust code) (refused "The Bitwarden CLI stopped")
      answer <- trySync (call session "GET" "/status" [] Nothing)
      unless (either (const False) (const True) answer) (threadDelay 200000 >> await session)
    dial path = bracketOnError (Socket.socket Socket.AF_UNIX Socket.Stream 0) Socket.close $ \socket -> do
      Socket.connect socket (Socket.SockAddrUnix path)
      socketConnection socket 65536
    command label environment args =
      timeout 60000000 (capture (child settings environment args)) >>= \case
        Just (ExitSuccess, output) -> pure output
        _ -> refused ("The Bitwarden CLI could not " ++ label)

child :: Settings -> [(String, String)] -> [String] -> CreateProcess
child settings environment args = (proc settings.program args) {env = Just (nubBy ((==) `on` fst) environment), cwd = Just settings.directory, close_fds = True}

withNull :: (Handle -> IO a) -> IO a
withNull = withFile "/dev/null" ReadWriteMode

spawn :: CreateProcess -> Handle -> IO ProcessHandle
spawn process null' = do
  (_, _, _, handle) <- createProcess process {std_in = UseHandle null'}
  pure handle

capture :: CreateProcess -> IO (ExitCode, ByteString)
capture process = withNull $ \null' ->
  bracket
    (createProcess process {std_in = UseHandle null', std_out = CreatePipe, std_err = UseHandle null'})
    (\(_, output, _, handle) -> stop handle `finally` mapM_ hClose output)
    $ \(_, output, _, handle) -> do
      text <- maybe (pure "") BS.hGetContents output
      code <- waitForProcess handle
      pure (code, text)

stop :: ProcessHandle -> IO ()
stop handle = do
  terminateProcess handle
  ended <- timeout 5000000 (waitForProcess handle)
  when (isNothing ended) $ do
    getPid handle >>= mapM_ (signalProcess sigKILL)
    void (waitForProcess handle)

close :: Settings -> Session -> IO ()
close settings session = stop session.server `finally` removePathForcibly settings.directory

call :: Session -> Method -> ByteString -> Query -> Maybe Value -> IO (Maybe Value)
call session method path parameters body = do
  base <- Http.parseRequest "http://localhost:8087"
  answer <-
    Http.httpLbs
      ( Http.setQueryString
          parameters
          base
            { Http.method = method,
              Http.path = path,
              Http.requestHeaders = [("Content-Type", "application/json")],
              Http.requestBody = Http.RequestBodyLBS (maybe "" encode body)
            }
      )
      session.manager
  pure (decode (Http.responseBody answer))

ask :: Session -> String -> Method -> ByteString -> Query -> Maybe Value -> (Value -> Parser a) -> IO a
ask session label method path parameters body parser =
  trySync (call session method path parameters body) >>= \case
    Right (Just answer) -> do
      ok <- parsed label (withObject "answer" (.: "success")) answer
      -- The CLI's message can quote the request.
      unless ok (refused (label ++ " failed in the Bitwarden CLI"))
      parsed label parser answer
    _ -> refused (label ++ " got no answer from the Bitwarden CLI")

query :: Session -> String -> ByteString -> Query -> (Value -> Parser a) -> IO a
query session label path parameters parser =
  ask session label "GET" path parameters Nothing (withObject "answer" (\o -> o .: "data" >>= parser))

entries :: (Value -> Parser a) -> Value -> Parser [a]
entries parser = withObject "list" $ \o -> o .: "data" >>= mapM parser

change :: Session -> String -> Method -> ByteString -> Query -> Maybe Value -> IO ()
change session label method path parameters body = do
  countWrite session.api
  ask session label method path parameters body (const (pure ()))

-- Signing in has synchronized the vault already. Each further time counts as
-- a sign-in, of which Vaultwarden allows one a minute after a burst of ten.
sync :: Session -> IO ()
sync session = ask session "Synchronizing the vault" "POST" "/sync" [("force", Just "true")] Nothing (const (pure ()))
