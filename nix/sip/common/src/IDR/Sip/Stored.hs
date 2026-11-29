-- What a program of the gateway keeps in a file for a later run, which may be
-- of a newer version of the program: with the version of its format, so that
-- a program reads only what it knows, and a newer one can tell an older
-- format apart.
module IDR.Sip.Stored
  ( Stored (..),
    formatVersion,
    store,
    stored,
    unwrap,
    cached,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseEither)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (trySync)

-- The version of every format that the gateway's programs write now.
formatVersion :: Integer
formatVersion = 1

-- What a file holds: content of this version, content of another version,
-- or nothing that can be read, as when there is no such file.
data Stored a = Stored a | Other Integer | Missing

data Envelope a = Envelope Integer (Maybe a)

instance (FromJSON a) => FromJSON (Envelope a) where
  parseJSON = withObject "stored content" $ \o -> do
    version <- o .: "version"
    -- The content of another version is not looked at.
    if version == formatVersion then Envelope version . Just <$> o .: "content" else pure (Envelope version Nothing)

store :: (ToJSON a) => FilePath -> a -> IO ()
store file content = do
  target <- privateFile file
  write Atomic Nothing target (BL.toStrict (encode (object ["version" .= formatVersion, "content" .= content])))

unwrap :: (FromJSON a) => ByteString -> Stored a
unwrap bytes = case eitherDecodeStrict' bytes >>= parseEither parseJSON of
  Right (Envelope _ (Just content)) -> Stored content
  Right (Envelope version Nothing) -> Other version
  Left _ -> Missing

-- Also behind a link.
stored :: (FromJSON a) => FilePath -> IO (Stored a)
stored file = either (const Missing) unwrap <$> trySync (BS.readFile file)

-- What a file holds that the program can make again: nothing when it is of
-- another version.
cached :: (FromJSON a) => FilePath -> IO (Maybe a)
cached file = do
  found <- stored file
  pure $ case found of
    Stored content -> Just content
    _ -> Nothing
