{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- State that idr's programs keep in files, each {"version": n, "state": ...},
-- and JSON read from files and commands.
module IDR.Common.State
  ( encodeState,
    readState,
    readStateWith,
    readSaved,
    Held (..),
    readHeld,
    readJson,
    decodeJson,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON, ToJSON, Value, eitherDecodeStrict', encode, object, parseJSON, withObject, (.:), (.=))
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (logLine, trySync)

encodeState :: (ToJSON a) => Int -> a -> ByteString
encodeState version state =
  BL.toStrict (encode (object ["version" .= version, "state" .= state])) <> "\n"

-- State that can be rebuilt. A malformed file, or one of another version, as
-- one that a newer release wrote before a rollback, counts as missing and is
-- logged; the program writes it again. Errors reading it are thrown.
readState :: (FromJSON a) => Int -> FilePath -> IO (Maybe a)
readState version = readStateWith version parseJSON

readStateWith :: Int -> (Value -> Parser a) -> FilePath -> IO (Maybe a)
readStateWith version parser path =
  readHeld version parser path >>= \case
    Absent -> pure Nothing
    Held state -> pure (Just state)
    Unusable reason -> Nothing <$ logLine (path ++ ": ignored: " ++ reason)

-- A cache carried over a restart: a file that cannot be read counts as
-- missing too.
readSaved :: (FromJSON a) => Int -> FilePath -> IO (Maybe a)
readSaved version path = either (const Nothing) id <$> trySync (readState version path)

-- State whose loss would do harm, as a key: a malformed file, or one of
-- another version, is never taken for a missing one.
data Held a = Absent | Held a | Unusable String

-- Errors reading the file, other than its absence, are thrown.
readHeld :: Int -> (Value -> Parser a) -> FilePath -> IO (Held a)
readHeld version parser path =
  readOptionalFile path >>= \case
    Nothing -> pure Absent
    Just bytes -> pure (either Unusable Held (eitherDecodeStrict' bytes >>= parseEither envelope))
  where
    envelope = withObject "state" $ \o -> do
      found <- o .: "version"
      unless (found == version) $
        fail ("version " ++ show (found :: Int) ++ ", expected " ++ show version)
      o .: "state" >>= parser

readJson :: (FromJSON a) => FilePath -> IO a
readJson path = BS.readFile path >>= decodeJson path

decodeJson :: (FromJSON a) => String -> ByteString -> IO a
decodeJson source = either (fail . ((source ++ ": ") ++)) pure . eitherDecodeStrict'
