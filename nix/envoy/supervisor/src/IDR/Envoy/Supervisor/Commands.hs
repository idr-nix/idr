-- The steps of the service around its Envoys.
module IDR.Envoy.Supervisor.Commands
  ( prepare,
    started,
    reload,
    stop,
    metrics,
    prometheus,
    secrets,
    stage,
    pin,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (forM, forM_, unless, when)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (callChild, filterBytes)
import IDR.Envoy.Supervisor.Admin (Method (..), admin)
import IDR.Envoy.Supervisor.Applied (applied, baseline, everything)
import IDR.Envoy.Supervisor.Install (accept, install)
import IDR.Envoy.Supervisor.Run (Outcome (..), Request (..))
import IDR.Envoy.Supervisor.Runtime
import System.Directory (createDirectory, createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO.Error (catchIOError, isAlreadyExistsError)
import System.Posix.Files (createSymbolicLink, fileGroup, fileOwner, getFileStatus, rename, setFileMode)
import System.Posix.Process (getProcessID)
import System.Process (readProcess, readProcessWithExitCode)

validate :: FilePath -> IO ()
validate directory = do
  (program, arguments) <- command directory
  callChild program (arguments ++ ["--config-path", directory </> "validate.json", "--mode", "validate"])

-- Validates the configuration with the staged secrets and installs it, for
-- the first Envoy.
prepare :: Runtime -> FilePath -> IO ()
prepare run@(Runtime root) directory = do
  -- A runtime directory kept across restarts still holds the previous run's
  -- state, which no longer applies.
  forM_ ["stuck", "requested", "outcome", "current"] $ \file -> removeIfExists (root </> file)
  validate directory
  install run directory Nothing

-- Waits until the first Envoy has started and applied the resources.
started :: Runtime -> IO ()
started run = do
  outcome run "start"
  applied run everything Nothing Nothing
  accept run

-- Validates the configuration with the staged secrets, installs it, and
-- waits until Envoy applies it. When the serving Envoy cannot apply it, run
-- starts a new Envoy, which alone is judged: the serving one may refuse
-- resources that only the new bootstrap or package supports.
reload :: Runtime -> FilePath -> IO ()
reload run@(Runtime root) directory = do
  stuck <- readOptionalFile (root </> "stuck")
  forM_ stuck (fail . T.unpack . TE.decodeUtf8)
  validate directory
  current <- readOptionalFile (root </> "current")
  staged <- fingerprint run directory Staged
  before <- if current == Just (TE.encodeUtf8 staged) then Just <$> baseline run else pure Nothing
  install run directory before
  asked <- T.pack . concatMap hex . BS.unpack <$> getRandomBytes 16
  installed <- fingerprint run directory Installed
  put (BL.toStrict (encode (Request asked installed))) (root </> "requested")
  outcome run asked
  applied run everything before (Just directory)
  accept run
  where
    hex byte = [digits !! fromIntegral (byte `div` 16), digits !! fromIntegral (byte `mod` 16)]
    digits = "0123456789abcdef" :: String

-- Waits for run's answer to a request.
outcome :: Runtime -> Text -> IO ()
outcome (Runtime root) asked = do
  deadline <- (+ 60) <$> now
  let attempt = do
        written <- readOptionalFile (root </> "outcome")
        case written >>= either (const Nothing) Just . eitherDecodeStrict' of
          Just answer | answered answer == asked -> unless (ok answer) (fail (T.unpack (message answer)))
          _ -> do
            time <- now
            when (time > deadline) $ fail "Envoy did not start the configuration within 60 seconds"
            threadDelay 200000
            attempt
  attempt

-- Before the service stops, lets clients finish for the given seconds: Envoy
-- closes each connection after its current request, so clients move on to
-- another instance.
stop :: Runtime -> Int -> IO ()
stop run seconds = do
  failing <- trySync (admin run Post 2 "/healthcheck/fail")
  case failing of
    Left _ -> logLine "Envoy's admin interface does not answer, so its connections end now"
    Right _ -> threadDelay (seconds * 1000000)

-- The user and group of the runtime directory, which may be a link to the
-- private one of a dynamic user; never root.
owner :: Runtime -> String -> IO (String, String)
owner (Runtime root) consequence = do
  status <- getFileStatus root
  when (fileOwner status == 0) $ fail ("Envoy's runtime directory " ++ root ++ " belongs to root, so " ++ consequence)
  pure (show (fileOwner status), show (fileGroup status))

-- Writes Envoy's statistics for node-exporter's textfile collector, each
-- series labelled with the service, or removes them while it does not run.
-- Root reads them as Envoy's user from inside its network namespace: the
-- runtime directory, which tells the admin interface, is that user's.
metrics :: Runtime -> FilePath -> String -> FilePath -> IO ()
metrics run file service namespace = do
  (active, _, _) <- readProcessWithExitCode "systemctl" ["is-active", "--quiet", service ++ ".service"] ""
  if active /= ExitSuccess
    then removeIfExists file
    else do
      (user, group) <- owner run "its statistics were not read"
      self <- getExecutablePath
      text <- T.pack <$> readProcess "nsenter" ["--net=" ++ namespace, "setpriv", "--reuid", user, "--regid", group, "--clear-groups", self, "prometheus"] ""
      let series = T.unlines (map (labelled (T.pack ("service=\"" ++ service ++ "\""))) (T.lines text))
      target <- privateFile file
      write Atomic Nothing target (TE.encodeUtf8 (T.stripEnd series <> "\n"))

-- A series with the label: first of its labels, or its only one.
labelled :: Text -> Text -> Text
labelled label line = case T.uncons rest of
  _ | T.null name -> line
  Just ('{', labels) -> case T.uncons labels of
    Just ('}', after) -> name <> "{" <> label <> "}" <> after
    Just _ -> name <> "{" <> label <> "," <> labels
    Nothing -> line
  Just (' ', _) -> name <> "{" <> label <> "}" <> rest
  _ -> line
  where
    (name, rest) = T.break (\character -> isSpace character || character `elem` ("#{" :: String)) line

-- Prints Envoy's statistics in Prometheus's format.
prometheus :: Runtime -> IO ()
prometheus run = admin run Get 10 "/stats/prometheus" >>= BL.putStr

-- A secret on its way from root to Envoy's user.
data Carried = Carried FilePath BS.ByteString

instance ToJSON Carried where
  toJSON (Carried named content) = object ["name" .= named, "content" .= TE.decodeUtf8 (Base64.encode content)]

instance FromJSON Carried where
  parseJSON = withObject "secret" $ \o -> do
    content <- o .: "content"
    Carried <$> o .: "name" <*> either fail pure (Base64.decode (TE.encodeUtf8 content))

-- As root, reads the listed secrets for stage, which writes them as Envoy's
-- user: root writes nothing in a directory that user owns.
secrets :: Runtime -> FilePath -> IO ()
secrets run directory = do
  (user, group) <- owner run "no secrets were staged"
  found <- listed directory
  contents <- forM found $ \secret -> Carried (name secret) <$> BS.readFile (source secret)
  self <- getExecutablePath
  (status, _, errors) <- filterBytes "setpriv" ["--reuid", user, "--regid", group, "--clear-groups", self, "stage"] (BL.toStrict (encode contents))
  unless (status == ExitSuccess) $ fail ("the secrets were not staged: " ++ BC.unpack errors)

-- Stages the secrets on input for validation; install puts them in place.
stage :: Runtime -> IO ()
stage (Runtime root) = do
  contents <- BS.getContents >>= either fail pure . eitherDecodeStrict'
  let staged = root </> "staged"
  createDirectoryIfMissing False staged
  forM_ contents $ \(Carried named content) -> do
    target <- privateFile (staged </> named)
    write Atomic (Just 0o400) target content
  present <- files staged
  forM_ present $ \file -> unless (takeFileName file `elem` [named | Carried named _ <- contents]) (removeIfExists file)

-- As root, pins the generation that a file names for all startup commands,
-- including the privileged ones: only root can change the link, even if
-- the file names another generation while the service starts.
pin :: FilePath -> FilePath -> IO ()
pin pointer link = do
  generation <- takeWhile (/= '\n') . BC.unpack <$> BS.readFile pointer
  ensure (takeDirectory link)
  -- Hidden, with this process's number: no service's link has such a name.
  process <- getProcessID
  let temporary = takeDirectory link </> (".pin-" ++ show process)
  removeIfExists temporary
  createSymbolicLink generation temporary
  rename temporary link
  where
    -- Envoy's user follows the link, whatever the mask of the service: each
    -- directory that is made is one that anyone may enter.
    ensure directory = do
      present <- doesDirectoryExist directory
      unless present $ do
        ensure (takeDirectory directory)
        -- Another service may make it at the same time.
        createDirectory directory `catchIOError` \failure -> unless (isAlreadyExistsError failure) (ioError failure)
        setFileMode directory 0o755
