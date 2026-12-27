{-# LANGUAGE OverloadedStrings #-}

-- Logs a developer in at an OpenID Connect issuer. A browser signs in, by
-- the authorization code flow with PKCE for a public client, or on another
-- device by the device authorization grant. The ID token that comes back
-- goes into a netrc file as the password of a host, from where Nix sends it
-- to a binary cache, or the tokens are printed as JSON for another program.
module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Exception (bracket, catch, try)
import Control.Monad (forever, unless, void)
import Crypto.Hash (SHA256 (..), hashWith)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), eitherDecode, eitherDecodeStrict, encode, object, withObject, (.:), (.:?), (.=))
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64.URL qualified as Base64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.List (partition)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Network.HTTP.Client (HttpException (..), Manager, Request, httpLbs, parseRequest, responseBody, responseStatus, urlEncodedBody)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.TLS (newTlsManager)
import Network.HTTP.Types.Status (statusCode)
import Network.HTTP.Types.URI (parseQuery, renderSimpleQuery)
import Network.Socket (Family (AF_INET), PortNumber, SockAddr (SockAddrInet), Socket, SocketOption (ReuseAddr), SocketType (Stream), accept, bind, close, defaultProtocol, listen, setSocketOption, socket, tupleToHostAddress)
import Network.Socket.ByteString qualified as Socket
import Options.Applicative hiding (action)
import System.Directory (XdgDirectory (XdgConfig), createDirectoryIfMissing, doesFileExist, findExecutable, getXdgDirectory, renameFile)
import System.Exit (die)
import System.FilePath (takeDirectory, (<.>))
import System.IO (hClose, hPutStrLn, stderr)
import System.Posix.Files (setFdMode)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), defaultFileFlags, fdToHandle, openFd)
import System.Process (CreateProcess (close_fds, std_out), StdStream (UseHandle), createProcess, proc)
import System.Timeout (timeout)

data Options = Options
  { issuer :: String,
    clientId :: Text,
    kept :: Kept,
    scopes :: [Text],
    parameters :: [(ByteString, ByteString)],
    port :: PortNumber,
    byDevice :: Bool,
    noBrowser :: Bool
  }

-- Where the tokens go: the ID token into the entry of a host in a netrc
-- file, beside the entries of other hosts, or all of them to the output.
data Kept = Netrc String (Maybe FilePath) | Json

options :: Parser Options
options =
  Options
    <$> strOption (long "issuer" <> metavar "URL" <> help "The OpenID Connect issuer")
    <*> strOption (long "client-id" <> metavar "ID" <> help "The public client that the issuer has for this login")
    <*> (netrc <|> flag' Json (long "json" <> help "Print the tokens as JSON instead of writing a netrc file"))
    <*> many (strOption (long "scope" <> metavar "SCOPE" <> help "A scope to ask for besides openid"))
    <*> many (option field (long "parameter" <> metavar "NAME=VALUE" <> help "A further field of the authorization request, such as audience"))
    <*> option auto (long "port" <> metavar "PORT" <> value 18581 <> showDefault <> help "The port of the client's redirect URI, http://127.0.0.1:PORT/callback")
    <*> switch (long "device" <> help "Log in on any device with a code that the issuer gives, where no browser reaches this command")
    <*> switch (long "no-browser" <> help "Print the address to open without opening a browser")
  where
    netrc =
      Netrc
        <$> option host (long "host" <> metavar "HOST" <> help "The host, such as a binary cache's, whose entry in the netrc file gets the ID token as its password")
        <*> optional (strOption (long "netrc-file" <> metavar "FILE" <> help "The netrc file to update, by default nix/netrc in the user's configuration directory"))
    host = eitherReader $ \given ->
      if not (null given) && not (any (\c -> isSpace c || c `elem` ("/@?#" :: String)) given)
        then Right given
        else Left "a host is a name such as cache.example.com, without a scheme or a path"
    field = eitherReader $ \given -> case break (== '=') given of
      (name@(_ : _), '=' : content) -> Right (BC.pack name, BC.pack content)
      _ -> Left "a parameter is NAME=VALUE"

data Provider = Provider {authorizationEndpoint :: String, tokenEndpoint :: String, deviceEndpoint :: Maybe String}

instance FromJSON Provider where
  parseJSON = withObject "OpenID Connect discovery document" $ \o ->
    Provider <$> o .: "authorization_endpoint" <*> o .: "token_endpoint" <*> o .:? "device_authorization_endpoint"

-- What the issuer gives a device to log in with: the code that the device
-- asks for its tokens with, and the code that its user confirms in a browser.
data Device = Device {deviceCode :: Text, userCode :: Text, verification :: String, verificationWithCode :: Maybe String, lifetime :: Int, interval :: Maybe Int}

instance FromJSON Device where
  parseJSON = withObject "device authorization response" $ \o ->
    Device <$> o .: "device_code" <*> o .: "user_code" <*> o .: "verification_uri" <*> o .:? "verification_uri_complete" <*> o .: "expires_in" <*> o .:? "interval"

data Refusal = Refusal Text (Maybe Text)

instance FromJSON Refusal where
  parseJSON = withObject "token error response" $ \o -> Refusal <$> o .: "error" <*> o .:? "error_description"

data Granted = Granted {idToken :: Text, accessToken :: Text, expiresIn :: Maybe Integer}

instance FromJSON Granted where
  parseJSON = withObject "token response" $ \o -> Granted <$> o .: "id_token" <*> o .: "access_token" <*> o .:? "expires_in"

data Claims = Claims {expires :: Integer, sessionNonce :: Maybe Text}

instance FromJSON Claims where
  parseJSON = withObject "ID token" $ \o -> Claims <$> o .: "exp" <*> o .:? "nonce"

main :: IO ()
main = do
  opts <- execParser (info (options <**> helper) (fullDesc <> progDesc "Log in at an OpenID Connect issuer with a browser, and keep the ID token for a host in Nix's netrc file, or print the tokens as JSON"))
  login opts `catch` \failure -> die ("Request failed: " ++ brief failure)
  where
    brief (HttpExceptionRequest request content) = BC.unpack (HTTP.host request) ++ ": " ++ show content
    brief (InvalidUrlException address reason) = address ++ ": " ++ reason

login :: Options -> IO ()
login opts = do
  manager <- newTlsManager
  discovery <- parseRequest (dropWhileEnd' (== '/') (issuer opts) ++ "/.well-known/openid-configuration")
  provider <- json "The issuer's discovery document" =<< answer manager discovery
  (granted, nonce) <- if byDevice opts then (,Nothing) <$> onDevice opts manager provider else fmap Just <$> inBrowser opts manager provider
  now <- round <$> getPOSIXTime
  let token = idToken granted
  claims <- case T.splitOn "." token of
    [_, payload, _] -> either (const (die "The issuer's ID token is not a JWT")) pure (Base64.decodeUnpadded (TE.encodeUtf8 payload) >>= eitherDecodeStrict)
    _ -> die "The issuer's ID token is not a JWT"
  unless (maybe True ((sessionNonce claims ==) . Just) nonce) $ die "The issuer's ID token is not for this login"
  let lasting = " until " ++ show (posixSecondsToUTCTime (fromInteger (expires claims)))
  case kept opts of
    Netrc host given -> do
      path <- maybe (getXdgDirectory XdgConfig "nix/netrc") pure given
      updateNetrc path host (TE.encodeUtf8 token)
      hPutStrLn stderr ("Logged in to " ++ host ++ lasting ++ ", in " ++ path)
    Json -> do
      BL.putStr . (<> "\n") . encode $
        object
          [ "issuer" .= issuer opts,
            "client_id" .= clientId opts,
            "id_token" .= token,
            "id_token_expires_at" .= expires claims,
            "access_token" .= accessToken granted,
            "expires_at" .= ((now +) <$> expiresIn granted)
          ]
      hPutStrLn stderr ("Logged in" ++ lasting)
  where
    dropWhileEnd' p = reverse . dropWhile p . reverse

-- The browser comes back to this program with a code, which gets the tokens.
-- Their ID token names the nonce of this login.
inBrowser :: Options -> Manager -> Provider -> IO (Granted, Text)
inBrowser opts manager provider = do
  verifier <- random 32
  state <- random 16
  nonce <- random 16
  let redirect = "http://127.0.0.1:" <> BC.pack (show (port opts)) <> "/callback"
      client = TE.encodeUtf8 (clientId opts)
      query =
        renderSimpleQuery
          False
          ( [ ("response_type", "code"),
              ("client_id", client),
              ("redirect_uri", redirect),
              ("scope", TE.encodeUtf8 (T.unwords ("openid" : scopes opts))),
              ("state", state),
              ("nonce", nonce),
              ("code_challenge", Base64.encodeUnpadded (convert (hashWith SHA256 verifier))),
              ("code_challenge_method", "S256")
            ]
              ++ parameters opts
          )
      endpoint = authorizationEndpoint provider
      address = endpoint ++ (if '?' `elem` endpoint then "&" else "?") ++ BC.unpack query
  code <- bracket (try (listener (port opts))) (either (const (pure ())) close) $ \bound -> do
    hPutStrLn stderr ("Open this address in a browser to log in:\n\n" ++ address ++ "\n")
    unless (noBrowser opts) (open address)
    browser <- case bound :: Either IOError Socket of
      Right sock -> pure (awaitCode sock state)
      Left reason -> never <$ hPutStrLn stderr ("Not listening for the browser: " ++ show reason)
    hPutStrLn stderr ("The issuer then sends the browser to " ++ BC.unpack redirect ++ ". If the browser cannot open that page, paste the page's address here:")
    timeout (600 * 1000000) (either id id <$> race browser (pasted state)) >>= maybe (die "Nobody logged in within ten minutes") pure
  exchange <- parseRequest (tokenEndpoint provider)
  let form =
        [ ("grant_type", "authorization_code"),
          ("code", code),
          ("redirect_uri", redirect),
          ("client_id", client),
          ("code_verifier", verifier)
        ]
  granted <- json "The issuer's token response" =<< answer manager (urlEncodedBody form exchange)
  pure (granted, TE.decodeUtf8 nonce)

-- The issuer gives a code to confirm in a browser on any device, and this
-- program asks for the tokens until that is done.
onDevice :: Options -> Manager -> Provider -> IO Granted
onDevice opts manager provider = do
  endpoint <- maybe (die "The issuer offers no login on another device") pure (deviceEndpoint provider)
  request <- parseRequest endpoint
  let client = TE.encodeUtf8 (clientId opts)
  device <- json "The issuer's device authorization" =<< answer manager (urlEncodedBody ([("client_id", client), ("scope", TE.encodeUtf8 (T.unwords ("openid" : scopes opts)))] ++ parameters opts) request)
  let address = fromMaybe (verification device) (verificationWithCode device)
  hPutStrLn stderr ("Open this address in a browser, on this or another device, to log in:\n\n" ++ address ++ "\n\nand confirm the code " ++ T.unpack (userCode device))
  unless (noBrowser opts) (open address)
  exchange <- parseRequest (tokenEndpoint provider)
  let form = [("grant_type", "urn:ietf:params:oauth:grant-type:device_code"), ("device_code", TE.encodeUtf8 (deviceCode device)), ("client_id", client)]
      ask wait = do
        threadDelay (wait * 1000000)
        response <- httpLbs (urlEncodedBody form exchange) manager
        let body = responseBody response
        case (statusCode (responseStatus response), eitherDecode body) of
          (200, _) -> json "The issuer's token response" body
          (_, Right (Refusal "authorization_pending" _)) -> ask wait
          (_, Right (Refusal "slow_down" _)) -> ask (wait + 5)
          (_, Right (Refusal reason detail)) -> die ("The issuer refused the login: " ++ T.unpack (T.intercalate ": " (reason : maybe [] pure detail)))
          (status, Left _) -> die (BC.unpack (HTTP.host exchange) ++ " answered " ++ show status ++ ": " ++ BC.unpack (BL.toStrict (BL.take 400 body)))
  timeout (lifetime device * 1000000) (ask (fromMaybe 5 (interval device))) >>= maybe (die "Nobody confirmed the code in time") pure

never :: IO a
never = forever (threadDelay 3600000000)

-- The body of a successful response, or the issuer's own account of a refusal.
answer :: Manager -> Request -> IO BL.ByteString
answer manager request = do
  response <- httpLbs request manager
  let status = statusCode (responseStatus response)
  unless (status == 200) $
    die (BC.unpack (HTTP.host request) ++ " answered " ++ show status ++ ": " ++ BC.unpack (BL.toStrict (BL.take 400 (responseBody response))))
  pure (responseBody response)

json :: (FromJSON a) => String -> BL.ByteString -> IO a
json what = either (\reason -> die (what ++ " is not as expected: " ++ reason)) pure . eitherDecode

random :: Int -> IO ByteString
random size = Base64.encodeUnpadded <$> getRandomBytes size

-- Without one, the address printed before is opened by hand. A browser that
-- the opener starts can outlive the login. It gets no descriptor that would
-- keep the callback port bound, and not the output, whose reader takes the
-- tokens from it and waits for its end.
open :: String -> IO ()
open address = do
  found <- mapM findExecutable ["xdg-open", "open"]
  case [program | Just program <- found] of
    program : _ -> void (try @IOError (createProcess (proc program [address]) {std_out = UseHandle stderr, close_fds = True}))
    [] -> pure ()

listener :: PortNumber -> IO Socket
listener number = do
  sock <- socket AF_INET Stream defaultProtocol
  setSocketOption sock ReuseAddr 1
  bind sock (SockAddrInet number (tupleToHostAddress (127, 0, 0, 1)))
  listen sock 4
  pure sock

-- What the issuer tells the browser in the query of the address that it
-- sends it to: the code of this login, named by its state, or why there is
-- none.
data Answer = Code ByteString | Refused String | Unrelated

answerIn :: ByteString -> ByteString -> Answer
answerIn state query = case (parameter "state" == Just state, parameter "code", parameter "error") of
  (True, Just code, Nothing) -> Code code
  (True, _, Just refusal) -> Refused ("The issuer refused the login: " ++ BC.unpack (BS.intercalate ": " (refusal : maybe [] pure (parameter "error_description"))))
  _ -> Unrelated
  where
    parameter name = lookup name (parseQuery query) >>= id

-- The browser comes back with the answer. Other requests, as for an icon,
-- get no answer of use and are waited out.
awaitCode :: Socket -> ByteString -> IO ByteString
awaitCode sock state = do
  outcome <- bracket (fst <$> accept sock) close $ \connection -> do
    request <- fromMaybe "" <$> timeout 5000000 (readHead connection "")
    let target = case BC.words (BC.takeWhile (/= '\r') request) of
          "GET" : found : _ -> found
          _ -> ""
        (path, query) = BC.break (== '?') target
    case if path == "/callback" then answerIn state query else Unrelated of
      Code code -> Right code <$ respond connection "200 OK" "You are logged in. Close this page and return to the terminal.\n"
      Refused why -> do
        respond connection "400 Bad Request" "The login was refused. Return to the terminal.\n"
        die why
      Unrelated -> Left () <$ respond connection "404 Not Found" "Not the login's answer.\n"
  either (const (awaitCode sock state)) pure outcome
  where
    readHead connection seen
      | "\r\n\r\n" `BS.isInfixOf` seen || BS.length seen > 16384 = pure seen
      | otherwise = do
          more <- Socket.recv connection 4096
          if BS.null more then pure seen else readHead connection (seen <> more)
    respond connection status body =
      Socket.sendAll connection $
        "HTTP/1.1 " <> status <> "\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: " <> BC.pack (show (BS.length body)) <> "\r\n\r\n" <> body

-- A browser that cannot reach this program's port, on another machine or
-- behind a firewall, still shows the address that the issuer sent it to. The
-- developer pastes it. Without a terminal, only the browser answers.
pasted :: ByteString -> IO ByteString
pasted state = do
  line <- try BC.getLine :: IO (Either IOError ByteString)
  case BC.strip <$> line of
    Left _ -> never
    Right "" -> pasted state
    Right given -> case answerIn state (if BC.elem '?' given then BC.dropWhile (/= '?') given else given) of
      Code code -> pure code
      Refused why -> die why
      Unrelated -> do
        hPutStrLn stderr "That is not the address of this login's answer. Paste the address of the page that the issuer sent the browser to:"
        pasted state

-- Replaces the host's entry and keeps the others. The entry is one line, as
-- this program writes it: one over several lines would keep the others. It
-- goes first, ahead of a `default` entry, which matches every host, and of a
-- macro that runs to the end of the file.
updateNetrc :: FilePath -> String -> ByteString -> IO ()
updateNetrc path host token = do
  createDirectoryIfMissing True (takeDirectory path)
  exists <- doesFileExist path
  entries <- if exists then BC.lines <$> BS.readFile path else pure []
  let machine = BC.pack host
      own line = case BC.words line of
        "machine" : name : _ -> name == machine
        _ -> False
      (previous, others) = partition own entries
  unless (all ((>= 6) . length . BC.words) previous) $
    die (path ++ ": the entry of " ++ host ++ " is not on one line. Remove it and log in again")
  writePrivate path (BC.unlines (BC.unwords ["machine", machine, "login", "idr-oidc-login", "password", token] : others))

-- Only the user reads the file, and a reader finds the earlier content or
-- this.
writePrivate :: FilePath -> ByteString -> IO ()
writePrivate path content = do
  let new = path <.> "new"
  let private = do
        fd <- openFd new WriteOnly defaultFileFlags {creat = Just 0o600, trunc = True}
        -- A file left by an earlier run keeps its mode.
        setFdMode fd 0o600
        fdToHandle fd
  bracket private hClose (`BS.hPut` content)
  renameFile new path
