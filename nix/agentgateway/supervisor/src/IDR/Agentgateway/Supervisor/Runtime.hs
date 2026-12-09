-- The files of agentgateway's supervisor.
--
-- A generation's directory holds config.json, agentgateway's configuration
-- with marks where the supervisor fills in; command, agentgateway's
-- executable and arguments, one per line; and settings.json, what the
-- supervisor itself needs. It is one generation's store path, so that an
-- operation never mixes two.
--
-- In $IDR_AGENTGATEWAY_RUNTIME, the runtime directory owned by
-- agentgateway's user, staged holds the secrets to validate; config.json,
-- command, settings.json, secrets, names.json, which tells each secret's
-- file, and mark, the end of the name of the backend that tells the
-- configuration, what agentgateway and its supervisor read, once valid; p/<number> the sockets of one process; serving the number
-- of the process that serves; requested the last request to run the installed
-- configuration; outcome run's answer to it; and current the startup settings
-- of the process that serves.
module IDR.Agentgateway.Supervisor.Runtime
  ( Runtime (..),
    runtime,
    Settings (..),
    Listed (..),
    settings,
    command,
    files,
    put,
    replace,
    sha256,
    located,
    textOf,
    variables,
    quoted,
    render,
    fingerprint,
    Staged (..),
    held,
    processDirectory,
    serving,
    now,
    vacating,
  )
where

import Control.Monad (unless)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (FromJSON (..), eitherDecodeStrict', encode, withObject, (.:), (.:?))
import Data.Aeson qualified as Aeson
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, readOptionalFile, write)
import Numeric (showHex)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Posix.Files (fileMode, getFileStatus)
import Text.Read (readMaybe)

newtype Runtime = Runtime FilePath

runtime :: IO Runtime
runtime = Runtime <$> getEnv "IDR_AGENTGATEWAY_RUNTIME"

-- Seconds on a clock that wall-clock changes leave alone.
now :: IO Double
now = getMonotonicTime

-- Seconds that a process of the other kind than the one that served waits at
-- most until the connections that the other closed release its ports: a
-- minute in TIME-WAIT or FIN-WAIT-2, and a margin. See Ports.hs.
vacating :: Int
vacating = 70

decodeFile :: (FromJSON a) => FilePath -> IO a
decodeFile file = BS.readFile file >>= either (fail . ((file ++ ": ") ++)) pure . eitherDecodeStrict'

command :: FilePath -> IO (FilePath, [String])
command directory = do
  written <- map T.unpack . T.lines . TE.decodeUtf8 <$> BS.readFile (directory </> "command")
  case written of
    program : arguments -> pure (program, arguments)
    [] -> fail (directory </> "command names no program")

-- A secret that agentgateway reads from its file, or one that the
-- configuration holds itself, as agentgateway takes it in no other way.
-- Either way, one of the startup settings is read by a new process only.
-- A secret that agentgateway takes from its environment names its variable.
data Listed = Listed {source :: FilePath, name :: FilePath, inline :: Bool, early :: Bool, variable :: Maybe String}

instance FromJSON Listed where
  parseJSON = withObject "secret" $ \o -> Listed <$> o .: "source" <*> o .: "name" <*> o .: "inline" <*> o .: "startup" <*> o .:? "variable"

data Settings = Settings
  { -- What a running agentgateway cannot apply, but for the secrets that the
    -- configuration holds.
    startup :: Text,
    secrets :: [Listed],
    -- The address that serves the statistics of the process that serves.
    stats :: Maybe Text,
    -- Whether a new process may start beside the one that serves.
    overlap :: Bool,
    -- Seconds that a process has to end its connections.
    drain :: Int,
    environment :: Map String String
  }

instance FromJSON Settings where
  parseJSON = withObject "settings" $ \o ->
    Settings <$> o .: "startup" <*> o .: "secrets" <*> o .: "stats" <*> o .: "overlap" <*> o .: "drain" <*> o .: "environment"

settings :: FilePath -> IO Settings
settings directory = decodeFile (directory </> "settings.json")

-- The entries of a directory, if it exists, as paths, in order, but those
-- that are hidden, as a file that is being written.
files :: FilePath -> IO [FilePath]
files directory = map (directory </>) . sort . filter (not . isPrefixOf ".") <$> listIfPresent directory

-- Writes a file by a move, which agentgateway watches for.
put :: ByteString -> FilePath -> IO ()
put content target = do
  file <- privateFile target
  write Atomic Nothing file content

-- Replaces a file only when it changed, with the source's mode.
replace :: FilePath -> FilePath -> IO ()
replace from target = do
  content <- BS.readFile from
  previous <- readOptionalFile target
  unless (previous == Just content) $ do
    status <- getFileStatus from
    file <- privateFile target
    write Atomic (Just (fileMode status .&. 0o777)) file content

sha256 :: ByteString -> Text
sha256 content = T.pack (show (hash content :: Digest SHA256))

data Staged = Staged | Installed

-- Where the secrets are: as staged, or as installed.
held :: Runtime -> Staged -> FilePath
held (Runtime root) Staged = root </> "staged"
held (Runtime root) Installed = root </> "secrets"

-- Where each secret is. A staged one has its name. An installed one is named
-- after its content too, as names tells: a configuration and the secrets
-- that it reads change at once, and the previous ones stay for the previous
-- configuration.
located :: Runtime -> Staged -> IO (Listed -> FilePath)
located run Staged = pure (\secret -> held run Staged </> name secret)
located run@(Runtime root) Installed = do
  names <- decodeFile (root </> "names.json") :: IO (Map FilePath FilePath)
  pure (\secret -> held run Installed </> Map.findWithDefault (name secret) (name secret) names)

-- A generation's configuration as agentgateway reads it: with the secrets'
-- files, with a backend named after all of it and after the secrets, which
-- tells a process that applied it, and with the secrets that the
-- configuration holds itself; and the end of that backend's name.
-- agentgateway expands variables in the file, so a `$` of a secret is
-- doubled, as the generation's own are.
render :: Runtime -> FilePath -> Staged -> IO (ByteString, Text)
render run directory staged = do
  template <- TE.decodeUtf8 <$> BS.readFile (directory </> "config.json")
  found <- secrets <$> settings directory
  file <- located run staged
  let placed = foldl' (\text secret -> T.replace ("@IDR_SECRETS@/" <> T.pack (name secret)) (T.pack (file secret)) text) template found
  contents <- mapM (BS.readFile . file) found
  texts <- sequence [(T.pack (name secret),) . T.replace "$" "$$" . quoted <$> textOf secret content | (secret, content) <- zip found contents, inline secret]
  let mark = T.take 16 (sha256 (TE.encodeUtf8 (T.concat (placed : map sha256 contents))))
      held' = Map.fromList texts
      -- In one pass, last, so that nothing of a secret is taken for a mark.
      opening = "@IDR_INLINE_"
      fill piece = case T.breakOn "@" piece of
        (named, rest) | Just content <- Map.lookup named held', not (T.null rest) -> content <> T.drop 1 rest
        _ -> opening <> piece
      filled = case T.splitOn opening (T.replace "@IDR_GENERATION@" mark placed) of
        first : pieces -> T.concat (first : map fill pieces)
        [] -> ""
  pure (TE.encodeUtf8 filled, mark)

-- A process's environment: the settings', and the secrets that agentgateway
-- takes from its environment.
variables :: Runtime -> Staged -> Settings -> IO (Map String String)
variables run staged found = do
  file <- located run staged
  taken <- sequence [(named,) . T.unpack <$> (BS.readFile (file secret) >>= textOf secret) | secret <- secrets found, Just named <- [variable secret]]
  pure (Map.union (Map.fromList taken) (environment found))

-- A secret that the configuration holds, as text, without the line's end
-- that a file has.
textOf :: Listed -> ByteString -> IO Text
textOf secret content = case TE.decodeUtf8' content of
  Left _ -> fail ("The secret " ++ source secret ++ " is no UTF-8 text, which agentgateway's configuration could hold")
  Right text -> pure (T.dropWhileEnd (== '\n') text)

-- A text as a JSON string's content, also with the characters escaped that
-- JSON allows raw but agentgateway's parser does not.
quoted :: Text -> Text
quoted text = T.concatMap escape (T.dropEnd 1 (T.drop 1 (TE.decodeUtf8 (BL.toStrict (encode (Aeson.String text))))))
  where
    escape c
      | c == '\DEL' || (c >= '\x80' && c <= '\x9f') || c == '\xfffe' || c == '\xffff' =
          let digits = showHex (fromEnum c) ""
           in T.pack ("\\u" ++ replicate (4 - length digits) '0' ++ digits)
      | otherwise = T.singleton c

-- What a running agentgateway cannot apply without starting anew: the
-- startup settings, the command, and the secrets of the startup settings, as
-- installed or, before that, as staged.
fingerprint :: Runtime -> FilePath -> Staged -> IO Text
fingerprint run@(Runtime root) directory staged = do
  let base = case staged of
        Staged -> directory
        Installed -> root
  found <- settings base
  file <- located run staged
  -- A secret that the configuration holds elsewhere changes its file, which a
  -- running agentgateway reads again.
  read' <- mapM (fmap sha256 . BS.readFile . file) [secret | secret <- secrets found, early secret]
  written <- sha256 <$> BS.readFile (base </> "command")
  pure (sha256 (BC.pack (T.unpack (T.concat (startup found : written : read')))))

-- The directory of a process's sockets.
processDirectory :: Runtime -> Int -> FilePath
processDirectory (Runtime root) number = root </> "p" </> show number

-- The number of the process that serves.
serving :: Runtime -> IO (Maybe Int)
serving (Runtime root) = (>>= readMaybe . BC.unpack) <$> readOptionalFile (root </> "serving")
