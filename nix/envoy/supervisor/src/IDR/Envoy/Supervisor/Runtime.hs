-- The files of Envoy's supervisor.
--
-- A generation's directory holds envoy.json, the bootstrap; validate.json, the
-- same configuration with every resource inlined; command, Envoy's executable
-- and arguments, one per line; secrets.json, the source path, name and kind
-- (static or versioned) of each secret; and xds, the dynamic resources, one
-- file each. It is one generation's store path, so that an operation never
-- mixes two.
--
-- In $IDR_ENVOY_RUNTIME, the runtime directory owned by Envoy's user, staged
-- holds the secrets to validate; envoy.json, command, secrets and xds what
-- Envoy reads, once valid; requested the last request to run the installed
-- configuration; outcome run's answer to it; and stuck why no new Envoy can
-- start, once one failed.
module IDR.Envoy.Supervisor.Runtime
  ( Runtime (..),
    runtime,
    Kind (..),
    Listed (..),
    listed,
    command,
    files,
    put,
    replace,
    sha256,
    discoveryResponse,
    fingerprint,
    Staged (..),
    now,
    decodeFile,
    applyTimeout,
    startupTimeout,
  )
where

import Control.Monad (unless)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (FromJSON (..), Value, eitherDecodeStrict', encode, object, withObject, withText, (.:), (.=))
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, readOptionalFile, write)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Posix.Files (fileMode, getFileStatus)
import Text.Read (readMaybe)

-- Seconds that the service module gives: for Envoy to apply a kind of
-- resources, and for a new Envoy to serve.
applyTimeout, startupTimeout :: IO Int
applyTimeout = seconds "IDR_ENVOY_APPLY_TIMEOUT"
startupTimeout = seconds "IDR_ENVOY_STARTUP_TIMEOUT"

seconds :: String -> IO Int
seconds setting = do
  value <- readMaybe <$> getEnv setting
  case value of
    Just n | n > 0 -> pure n
    _ -> fail (setting ++ " must be a positive number of seconds")

newtype Runtime = Runtime FilePath

runtime :: IO Runtime
runtime = Runtime <$> getEnv "IDR_ENVOY_RUNTIME"

-- Seconds on a clock that wall-clock changes leave alone.
now :: IO Double
now = getMonotonicTime

decodeFile :: (FromJSON a) => FilePath -> IO a
decodeFile file = BS.readFile file >>= either (fail . ((file ++ ": ") ++)) pure . eitherDecodeStrict'

command :: FilePath -> IO (FilePath, [String])
command directory = do
  written <- map T.unpack . T.lines . TE.decodeUtf8 <$> BS.readFile (directory </> "command")
  case written of
    program : arguments -> pure (program, arguments)
    [] -> fail (directory </> "command names no program")

-- A static secret is the bootstrap's: only a new Envoy reads it again.
data Kind = Static | Versioned deriving (Eq)

instance FromJSON Kind where
  parseJSON = withText "kind" $ \kind -> case kind of
    "static" -> pure Static
    "versioned" -> pure Versioned
    _ -> fail ("unknown kind of secret: " ++ T.unpack kind)

data Listed = Listed {source :: FilePath, name :: FilePath, kind :: Kind}

instance FromJSON Listed where
  parseJSON = withObject "secret" $ \o -> Listed <$> o .: "source" <*> o .: "name" <*> o .: "kind"

listed :: FilePath -> IO [Listed]
listed directory = decodeFile (directory </> "secrets.json")

-- The entries of a directory, if it exists, as paths, in order, but those
-- that are hidden, as a file that is being written.
files :: FilePath -> IO [FilePath]
files directory = map (directory </>) . sort . filter (not . isPrefixOf ".") <$> listIfPresent directory

-- Writes a file by a move, which Envoy watches for.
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

-- The version identifies exactly the resources Envoy reads.
discoveryResponse :: [Value] -> ByteString
discoveryResponse resources =
  BL.toStrict (encode (object ["version_info" .= T.take 16 (sha256 (BL.toStrict (encode resources))), "resources" .= resources]))

data Staged = Staged | Installed

-- What a running Envoy cannot apply without starting anew: the bootstrap, the
-- command and the bootstrap's secrets, as installed or, before that, as staged.
fingerprint :: Runtime -> FilePath -> Staged -> IO Text
fingerprint (Runtime run) directory staged = do
  secrets <- listed directory
  let (base, held) = case staged of
        Staged -> (directory, run </> "staged")
        Installed -> (run, run </> "secrets")
      statics = [held </> name secret | secret <- secrets, kind secret == Static]
  hashes <- mapM (fmap sha256 . BS.readFile) ([base </> "envoy.json", base </> "command"] ++ statics)
  pure (sha256 (BC.pack (T.unpack (T.concat hashes))))
