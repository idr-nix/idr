-- | Applies a Grafana's declared resources through its API. `start` runs
-- before Grafana, `render` and `check` when the machine is built, `apply`
-- beside Grafana.
module Main (main) where

import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Int (Int64)
import Data.Map.Strict qualified as Map
import Data.Scientific (toBoundedInteger)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Grafana.Provision.Api (keygen)
import IDR.Grafana.Provision.Apply
import IDR.Grafana.Provision.Json (field, textField)
import IDR.Grafana.Provision.Render (check, render)
import System.Directory (createDirectoryIfMissing, removeFile)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Process (readProcessWithExitCode)

usage :: IO a
usage = do
  hPutStrLn stderr "usage: idr-grafana-provision start <runtime directory> | render <spec> <out> | check <spec> | apply --bundle <file> --url <url> [--host <name>] --key <file> --credentials <directory> [--lease <file>] [--metrics <file>] [--datasources <file> <file>] [--interval <seconds>] [--once] (--generation <n|now> | -- <the declaration's check command>...)"
  exitFailure

main :: IO ()
main =
  getArgs >>= \case
    ["start", directory] -> start directory
    ["render", spec, out] -> render spec out
    ["check", spec] -> check spec
    "apply" : options -> apply options
    _ -> usage

-- Grafana reads provisioning files on every start, including a restart
-- of a replica that missed a deployment.
start :: FilePath -> IO ()
start directory = do
  createDirectoryIfMissing False (directory </> "provision")
  keygen (directory </> "provision")
  mapM_ (createDirectoryIfMissing True . (provisioning </>)) ["datasources", "dashboards", "plugins", "alerting"]
  removeFile (provisioning </> "datasources" </> "idr.yaml") `catchIOError` \err ->
    if isDoesNotExistError err then pure () else ioError err
  where
    provisioning = directory </> "provisioning"

apply :: [String] -> IO ()
apply arguments = do
  let (options, command) = break (== "--") arguments
      flags = parse options
      one name' = case Map.lookup name' flags of
        Just [value] -> pure value
        _ -> usage
      optional name' = case Map.lookup name' flags of
        Just [value] -> Just value
        _ -> Nothing
  bundle' <- one "bundle"
  url' <- one "url"
  key' <- one "key"
  credentials' <- one "credentials"
  standing' <- case (optional "generation", drop 1 command) of
    -- Keep local versions comparable with any stored while on the mesh.
    (Just "now", []) -> do
      since <- floor <$> getPOSIXTime
      pure (pure (Current (generationOf since)))
    (Just generation', []) -> pure (pure (Current (read generation')))
    (Nothing, program : programArguments) -> pure (declared program programArguments)
    _ -> usage
  run
    Settings
      { bundlePath = bundle',
        url = url',
        host = optional "host",
        keyPath = key',
        credentials = credentials',
        leasePath = optional "lease",
        metrics = optional "metrics",
        datasources = case Map.lookup "datasources" flags of
          Just [source, target] -> Just (source, target)
          _ -> Nothing,
        interval = maybe 600 read (optional "interval"),
        once = Map.member "once" flags,
        standing = standing'
      }

-- | Options as `--name value...`, each with the values up to the next one.
parse :: [String] -> Map.Map String [String]
parse = go Map.empty
  where
    go found (('-' : '-' : name') : rest) =
      let (values, next) = break (\argument -> take 2 argument == "--") rest
       in go (Map.insert name' values found) next
    go found (_ : rest) = go found rest
    go found [] = found

-- | The mesh's answer for the declaration, from its check with `--json`:
-- whether the service follows this instance's declaration, and then its
-- generation, or that the mesh cannot tell yet, as before its stored value
-- is fresh for the workload's start.
declared :: FilePath -> [String] -> IO Standing
declared program programArguments = do
  (_, out, err) <- readProcessWithExitCode program (programArguments ++ ["--json"]) ""
  let answer = Aeson.decodeStrict (Text.encodeUtf8 (Text.pack out)) :: Maybe Value
      message = maybe (Text.strip (Text.pack (out <> err))) id (answer >>= textField "message")
  pure $ case answer of
    Just reply
      | field "version" reply == Just (Number 1) -> case (textField "answer" reply, field "generation" reply) of
          (Just "current", Just (Number seconds))
            | Just since <- toBoundedInteger seconds -> Current (generationOf since)
          (Just "another", _) -> Behind message
          _ -> Undecided message
    _ -> Undecided message

-- | The generation in seconds since 2026-01-01 00:00 UTC, the epoch of idr's
-- generations: Grafana keeps a data source's version, which the provisioner
-- sets to it, as a 32-bit integer, which seconds since 1970 overflow in 2038
-- and these in 2094. Subtracting a constant keeps their order. A time before
-- the epoch, which no declaration has, counts as its start.
generationOf :: Int64 -> Int64
generationOf since = max 2 (since - 1767225600)
