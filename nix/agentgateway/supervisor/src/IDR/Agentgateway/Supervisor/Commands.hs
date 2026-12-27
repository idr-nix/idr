-- The steps of the service around its agentgateway processes.
module IDR.Agentgateway.Supervisor.Commands
  ( prepare,
    started,
    reload,
    secrets,
    stage,
    pin,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (onException)
import Control.Monad (forM, forM_, unless, void, when)
import Crypto.Random (getRandomBytes)
import Data.Aeson (eitherDecodeStrict', encode)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isControl)
import Data.List (nub, sortOn)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Agentgateway.Supervisor.Run (Outcome (..), Request (..))
import IDR.Agentgateway.Supervisor.Runtime hiding (secrets)
import IDR.Agentgateway.Supervisor.Runtime qualified as Runtime
import IDR.Agentgateway.Supervisor.Socket (dump, synchronized)
import IDR.Common.File (readOptionalFile, removeIfExists)
import IDR.Common.Handover (carry, pin)
import IDR.Common.Handover qualified as Handover
import IDR.Common.Log (trySync)
import Numeric (showHex)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.Environment (getEnvironment, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Signals (nullSignal, signalProcess)
import System.Process (CreateProcess (env), proc, readCreateProcessWithExitCode)
import Text.Read (readMaybe)

-- Has agentgateway itself judge the generation's configuration, with the
-- staged secrets.
validate :: Runtime -> FilePath -> IO ()
validate run@(Runtime root) directory = do
  (program, arguments) <- command directory
  found <- settings directory
  (rendered, _) <- render run directory Staged
  let file = root </> "validate.json"
  put rendered file
  inherited <- getEnvironment
  -- No process listens on what the configuration names for one.
  own <- Map.insert "IDR_AGENTGATEWAY_PROCESS" (root </> "validate") <$> variables run Staged found
  let agentgateway = (proc program (arguments ++ ["--validate-only", "-f", file])) {env = Just (Map.toList (Map.union own (Map.fromList inherited)))}
  (status, output, errors) <- readCreateProcessWithExitCode agentgateway ""
  removeIfExists file
  -- What agentgateway tells may show a secret that the configuration holds:
  -- as it is, as the file has it, as agentgateway read it after expanding
  -- variables, or as Rust shows a text. The longest forms go first, so that
  -- none is left in part.
  held' <- mapM (\secret -> BS.readFile (held run Staged </> name secret) >>= textOf secret) (filter inline (Runtime.secrets found))
  let forms secret = [secret, quoted secret, T.replace "$" "$$" (quoted secret), debug secret]
      shown = sortOn (negate . T.length) (nub (concat [forms secret | secret <- held', not (T.null secret)]))
      told = foldl' (\text secret -> T.replace secret "<secret>" text) (T.pack (output ++ errors)) shown
  unless (status == ExitSuccess) $ fail ("agentgateway refuses this configuration:\n" ++ T.unpack told)
  where
    debug = T.concatMap $ \c -> case c of
      '\t' -> "\\t"
      '\r' -> "\\r"
      '\n' -> "\\n"
      '\\' -> "\\\\"
      '"' -> "\\\""
      _
        | isControl c -> T.pack ("\\u{" ++ showHex (fromEnum c) "}")
        | otherwise -> T.singleton c

-- Puts the staged secrets and the generation in place. Each secret's file is
-- named after its content too, so that the configuration and what it reads
-- change at once; the files of the previous configuration stay until this
-- one is applied.
install :: Runtime -> FilePath -> IO ()
install run@(Runtime root) directory = do
  found <- settings directory
  createDirectoryIfMissing False (held run Installed)
  names <- forM (Runtime.secrets found) $ \secret -> do
    content <- BS.readFile (held run Staged </> name secret)
    let named = name secret ++ "-" ++ T.unpack (T.take 16 (sha256 content))
    replace (held run Staged </> name secret) (held run Installed </> named)
    pure (name secret, named)
  put (BL.toStrict (encode (Map.fromList names))) (root </> "names.json")
  forM_ ["command", "settings.json"] $ \file -> BS.readFile (directory </> file) >>= (`put` (root </> file))
  (rendered, mark) <- render run directory Installed
  put (TE.encodeUtf8 mark) (root </> "mark")
  previous <- readOptionalFile (root </> "config.json")
  unless (previous == Just rendered) (put rendered (root </> "config.json"))

-- Removes the secrets' files that the installed configuration does not name.
tidy :: Runtime -> IO ()
tidy run@(Runtime root) = do
  found <- settings root
  file <- located run Installed
  present <- files (held run Installed)
  forM_ present $ \present' -> unless (present' `elem` map file (Runtime.secrets found)) (removeIfExists present')

-- Validates the configuration with the staged secrets and installs it, for
-- the first process.
prepare :: Runtime -> FilePath -> IO ()
prepare run@(Runtime root) directory = do
  -- A runtime directory kept across restarts still holds the previous run's
  -- state, which no longer applies.
  forM_ ["requested", "outcome", "current", "serving"] $ \file -> removeIfExists (root </> file)
  removePathForcibly (root </> "p")
  validate run directory
  install run directory

-- Waits until the first process is ready and applied the configuration.
started :: Runtime -> IO ()
started run = do
  -- The first process may wait for the ports that a stop left; see run.
  outcome run "start" (60 + vacating)
  applied run
  tidy run

-- Validates the configuration with the staged secrets, installs it, and
-- waits until agentgateway applied it. When the serving process cannot apply
-- its startup settings, run starts a new one. When the configuration does
-- not come to be served, the previous one is put back, and with it a process
-- of its startup settings, should one of the new ones have taken over.
reload :: Runtime -> FilePath -> IO ()
reload run@(Runtime root) directory = do
  validate run directory
  before <- settings root
  after <- settings directory
  let kept = map (root </>) ["names.json", "command", "settings.json", "mark", "config.json"]
  previous <- mapM readOptionalFile kept
  -- Where processes do not overlap, also when only one of the two settings
  -- has them do so, the serving one ends its connections first, and one of
  -- the other kind waits for its ports; so too on the way back.
  let limit
        | overlap before && overlap after = 60
        | otherwise = 60 + max (drain before) (drain after) + (if overlap before /= overlap after then vacating else 0)
      request = do
        asked <- T.pack . concatMap hex . BS.unpack <$> getRandomBytes 16
        installed <- fingerprint run root Installed
        put (BL.toStrict (encode (Request asked installed))) (root </> "requested")
        pure asked
      forth = do
        install run directory
        request >>= \asked -> outcome run asked limit
        applied run
      -- What fails here leaves the first failure to be told.
      back = void . trySync $ do
        forM_ (zip kept previous) (\(file, content) -> forM_ content (`put` file))
        request >>= \asked -> outcome run asked limit
  forth `onException` back
  tidy run
  where
    hex byte = [digits !! fromIntegral (byte `div` 16), digits !! fromIntegral (byte `mod` 16)]
    digits = "0123456789abcdef" :: String

-- Whether run may still act: systemd gives $MAINPID to no command that it
-- starts once run has exited. It restarts the service only once a reload has
-- ended, so none waits for a run that exited. A caller asks before it looks
-- for what run did, as run answers just before it exits.
supervised :: IO Bool
supervised = do
  named <- lookupEnv "MAINPID"
  case named >>= readMaybe of
    Nothing -> pure False
    Just process -> either (not . isDoesNotExistError) (const True) <$> tryIOError (signalProcess nullSignal process)

-- Waits for run's answer to a request.
outcome :: Runtime -> Text -> Int -> IO ()
outcome (Runtime root) asked seconds = do
  deadline <- (+ fromIntegral seconds) <$> now
  let attempt = do
        alive <- supervised
        written <- readOptionalFile (root </> "outcome")
        case written >>= either (const Nothing) Just . eitherDecodeStrict' of
          Just found | answered found == asked -> unless (ok found) (fail (T.unpack (message found)))
          _ -> do
            unless alive $ fail "agentgateway's supervisor exited before it started the configuration; its log tells why"
            time <- now
            when (time > deadline) $ fail ("agentgateway did not start the configuration within " ++ show seconds ++ " seconds")
            threadDelay 200000
            attempt
  attempt

-- Waits until the serving process tells the installed configuration's
-- backend, and that it applied all that it read: it tells the backend also
-- of a configuration whose listeners it could not open.
applied :: Runtime -> IO ()
applied run@(Runtime root) = do
  mark <- TE.decodeUtf8 <$> BS.readFile (root </> "mark")
  deadline <- (+ 30) <$> now
  let tells number = do
        told <- dump run number
        if maybe False (TE.encodeUtf8 ("idr-generation-" <> mark) `BS.isInfixOf`) told then synchronized run number else pure False
      attempt = do
        alive <- supervised
        number <- serving run
        first <- maybe (pure False) tells number
        -- It tells the backend a moment before whether it applied the rest.
        when first (threadDelay 500000)
        second <- if first then maybe (pure False) tells number else pure False
        unless second $ do
          unless alive $ fail "agentgateway's supervisor exited before the configuration was applied; its log tells why"
          time <- now
          when (time > deadline) $ fail "agentgateway did not apply the configuration within 30 seconds; its log tells why"
          threadDelay 200000
          attempt
  attempt

-- As root, reads the listed secrets for stage, which writes them as
-- agentgateway's user.
secrets :: Runtime -> FilePath -> IO ()
secrets (Runtime root) directory = do
  found <- Runtime.secrets <$> settings directory
  carry "agentgateway" root [(source secret, name secret) | secret <- found]

-- Stages the secrets on input for validation; install puts them in place.
stage :: Runtime -> IO ()
stage run = Handover.stage (held run Staged)
