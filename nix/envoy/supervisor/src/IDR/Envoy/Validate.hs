-- Validates Envoy's configuration where it is built, so that a build fails on
-- what Envoy refuses. The files that Envoy reads on the machine, such as
-- secrets and issued certificates, are not there, so each becomes a dummy of
-- its kind: a certificate with its key, session ticket keys, or a generic
-- secret. File access logs and event logs go to /dev/null. A configuration
-- that reads another kind of file on the machine is left to the deployment,
-- which validates it with the real files, and so is one whose error is about
-- a dummy or names a path on the machine, such as one that Envoy watches.
module IDR.Envoy.Validate (validate) where

import Control.Monad (unless)
import Data.Aeson (Value (..), eitherDecodeFileStrict', encodeFile)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.Foldable (toList)
import Data.List (nub)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (logLine)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), die)
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)

-- The configuration, Envoy's command, one argument a line, the directory of
-- dummies, and the file that tells the build that the configuration passed.
validate :: FilePath -> FilePath -> FilePath -> FilePath -> IO ()
validate config command dummies out = do
  envoy <- filter (not . null) . map T.unpack . T.lines . TE.decodeUtf8 <$> BS.readFile command
  (program, arguments) <- case envoy of
    program : arguments -> pure (program, arguments)
    [] -> die (command ++ " names no program")
  temporary <- fromMaybe "/tmp" <$> lookupEnv "TMPDIR"
  configuration <- dummied (T.pack dummies) [] <$> (eitherDecodeFileStrict' config >>= either die pure)
  case nub (localFiles [] configuration) of
    [] -> do
      let rewritten = temporary </> "validate.json"
      encodeFile rewritten configuration
      (status, output, errors) <- readProcessWithExitCode program (arguments ++ ["--config-path", rewritten, "--mode", "validate"]) ""
      unless (status == ExitSuccess) (judge configuration (T.pack (output ++ errors)))
    others -> logLine ("Not validated while building, as Envoy reads these files on the machine: " ++ T.unpack (T.intercalate ", " others))
  writeFile out ""
  where
    judge configuration output = do
      -- The error's own line, which names a file that Envoy failed to load.
      -- An error that shows the configuration does so after it, on the lines
      -- after it, or after a `{` as JSON.
      let marker = "error initializing configuration '"
          failure = fromMaybe "" (listToMaybe (filter (marker `T.isInfixOf`) (T.lines output)))
          reason = T.takeWhile (/= '{') (T.drop 3 (snd (T.breakOn "': " (snd (T.breakOnEnd marker failure)))))
          -- Whole paths, as Envoy names them, each a setting's or in its
          -- directory.
          named = machinePaths "" configuration
          below path setting = path == setting || (T.dropWhileEnd (== '/') setting <> "/") `T.isPrefixOf` path
          machine = [path | path <- namedPaths reason, any (below path) named]
      unless (T.pack dummies `T.isInfixOf` reason || not (null machine)) $ do
        logLine (T.unpack output)
        die "Envoy refuses this configuration"
      logLine (T.unpack failure)
      logLine "The deployment validates the rest with the machine's files."

-- The absolute paths that a message names, without the punctuation after them.
namedPaths :: Text -> [Text]
namedPaths = go True
  where
    go start text = case T.uncons text of
      Nothing -> []
      Just ('/', _)
        | start ->
            let (path, rest) = T.break ends text
             in T.dropWhileEnd (== '.') (T.dropWhileEnd (== ':') path) : go False rest
      Just (character, rest) -> go (isSpace character || character `elem` ("'\"=:(" :: String)) rest
    ends character = isSpace character || character `elem` ("'\",)" :: String)

local :: Value -> Bool
local (String text) = text /= "" && not ("/nix/store/" `T.isPrefixOf` text)
local _ = False

field :: Text -> KM.KeyMap Value -> Maybe Value
field = KM.lookup . Key.fromText

-- The value with each file that is not in the store replaced by a dummy of its
-- kind, which the fields that lead to it tell, where known.
dummied :: Text -> [Text] -> Value -> Value
dummied dummies fields value = case value of
  Array items -> Array (dummied dummies fields <$> items)
  Object object ->
    let record = KM.mapWithKey (\key -> dummied dummies (fields ++ [Key.toText key])) object
        dummy
          | maybe False local (field "filename" record) = case drop (length fields - 2) fields of
              [_, kind] | length fields >= 2, kind `elem` ["certificate_chain", "private_key", "trusted_ca"] -> Just "certificate.pem"
              ["session_ticket_keys", "keys"] -> Just "ticket-key"
              [_, "secret"] | length fields >= 2 -> Just "secret"
              _ -> Nothing
          | otherwise = Nothing
        null' key = if maybe False local (field key record) then KM.insert (Key.fromText key) (String "/dev/null") else id
     in Object $ case dummy of
          Just name -> KM.insert "filename" (String (dummies <> "/" <> name)) record
          Nothing
            | field "@type" record == Just (String "type.googleapis.com/envoy.extensions.access_loggers.file.v3.FileAccessLog"),
              maybe False local (field "path" record) ->
                KM.insert "path" (String "/dev/null") record
            -- The admin interface's access log, and outlier and health check
            -- events.
            | otherwise -> null' "event_log_path" (null' "access_log_path" record)
  _ -> value

-- Free-form fields hold data, not Envoy's settings.
settings :: KM.KeyMap Value -> [(Text, Value)]
settings object =
  [ (Key.toText key, inner)
  | (key, inner) <- KM.toList object,
    Key.toText key `notElem` ["metadata", "typed_metadata", "json_format", "typed_json_format", "static_layer", "filter_context"]
  ]

-- The files outside the store that the value names, each with its fields.
localFiles :: [Text] -> Value -> [Text]
localFiles fields value = case value of
  Array items -> concatMap (localFiles fields) (toList items)
  Object object ->
    let path = T.intercalate "." fields
        own = case (field "filename" object, field "environment_variable" object) of
          (Just (String file), _) | local (String file) -> [path <> " reads " <> file]
          (_, Just (String variable)) -> [path <> " reads the environment variable " <> variable]
          _ -> []
     in own ++ concat [localFiles (fields ++ [key]) inner | (key, inner) <- settings object]
  _ -> []

-- The paths outside the store that the settings name as files or
-- directories on the machine, which Envoy reads or watches. Other paths,
-- such as a health check's or a cookie's, are of requests, and free-form
-- fields hold data.
machinePaths :: Text -> Value -> [Text]
machinePaths parent value = case value of
  Array items -> concatMap (machinePaths parent) (toList items)
  Object object -> concat [named key inner | (key, inner) <- settings object]
  _ -> []
  where
    named key inner = case inner of
      String path | file key, local inner -> [path]
      _ -> machinePaths key inner
    -- Envoy also takes fields in lowerCamelCase.
    file key =
      key `elem` ["symlink_root", "symlinkRoot", "filename", "access_log_path", "accessLogPath", "event_log_path", "eventLogPath", "proto_descriptor", "protoDescriptor"]
        || ( key == "path"
               && parent
                 `elem` [ "path_config_source",
                          "pathConfigSource",
                          "watched_directory",
                          "watchedDirectory",
                          "pipe",
                          "key_log",
                          "keyLog",
                          "sds_config",
                          "sdsConfig",
                          "lds_config",
                          "ldsConfig",
                          "cds_config",
                          "cdsConfig",
                          "config_source",
                          "configSource"
                        ]
           )
