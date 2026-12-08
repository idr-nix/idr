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
import Control.Monad (forM_, unless, when)
import Crypto.Random (getRandomBytes)
import Data.Aeson (eitherDecodeStrict', encode)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Handover (carry, owner, pin)
import IDR.Common.Handover qualified as Handover
import IDR.Common.Log (logLine, trySync)
import IDR.Common.Process (filterBytes)
import IDR.Envoy.Supervisor.Admin (Method (..), admin)
import IDR.Envoy.Supervisor.Applied (applied, baseline, everything)
import IDR.Envoy.Supervisor.Endpoints (resetEndpoints)
import IDR.Envoy.Supervisor.Install (accept, install)
import IDR.Envoy.Supervisor.Run (Outcome (..), Request (..))
import IDR.Envoy.Supervisor.Runtime
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (stderr)
import System.Process (readProcess, readProcessWithExitCode)

-- Envoy warns at every use of an API that it marks as work in progress,
-- thousands of lines for one configuration, so its output is shown only when
-- it refuses.
validate :: FilePath -> IO ()
validate directory = do
  (program, arguments) <- command directory
  let whole = arguments ++ ["--config-path", directory </> "validate.json", "--mode", "validate"]
  (status, output, errors) <- filterBytes program whole BS.empty
  unless (status == ExitSuccess) $ do
    BS.hPut stderr (output <> errors)
    fail (unwords (program : whole) ++ " failed (" ++ show status ++ ")")

-- Validates the configuration with the staged secrets and installs it, for
-- the first Envoy.
prepare :: Runtime -> FilePath -> IO ()
prepare run@(Runtime root) directory = do
  -- A runtime directory kept across restarts still holds the previous run's
  -- state, which no longer applies.
  forM_ ["stuck", "requested", "outcome", "current"] $ \file -> removeIfExists (root </> file)
  resetEndpoints run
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
  -- run stops an Envoy that does not serve in time, and then answers.
  seconds <- (+ 10) <$> startupTimeout
  deadline <- (+ fromIntegral seconds) <$> now
  let attempt = do
        written <- readOptionalFile (root </> "outcome")
        case written >>= either (const Nothing) Just . eitherDecodeStrict' of
          Just answer | answered answer == asked -> unless (ok answer) (fail (T.unpack (message answer)))
          _ -> do
            time <- now
            when (time > deadline) $ fail ("Envoy did not start the configuration within " ++ show seconds ++ " seconds")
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
      (user, group) <- let Runtime root = run in owner "Envoy" root "its statistics were not read"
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

-- As root, reads the listed secrets for stage, which writes them as Envoy's
-- user.
secrets :: Runtime -> FilePath -> IO ()
secrets (Runtime root) directory = do
  found <- listed directory
  carry "Envoy" root [(source secret, name secret) | secret <- found]

-- Stages the secrets on input for validation; install puts them in place.
stage :: Runtime -> IO ()
stage (Runtime root) = Handover.stage (root </> "staged")
