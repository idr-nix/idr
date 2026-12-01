{-# LANGUAGE OverloadedStrings #-}

-- What root does for a service whose program runs as a user of its own, with
-- a runtime directory that this user owns: it pins the generation that the
-- service starts with, and reads the secrets for that user.
module IDR.Common.Handover
  ( pin,
    owner,
    carry,
    stage,
  )
where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf)
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, removeIfExists, write)
import IDR.Common.Process (filterBytes)
import System.Directory (createDirectory, createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (catchIOError, isAlreadyExistsError)
import System.Posix.Files (createSymbolicLink, fileGroup, fileOwner, getFileStatus, rename, setFileMode)
import System.Posix.Process (getProcessID)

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
    -- The service's user follows the link, whatever the mask of the service:
    -- each directory that is made is one that anyone may enter.
    ensure directory = do
      present <- doesDirectoryExist directory
      unless present $ do
        ensure (takeDirectory directory)
        -- Another service may make it at the same time.
        createDirectory directory `catchIOError` \failure -> unless (isAlreadyExistsError failure) (ioError failure)
        setFileMode directory 0o755

-- The user and group of the runtime directory of the named program, which
-- may be a link to the private one of a dynamic user; never root.
owner :: String -> FilePath -> String -> IO (String, String)
owner program root consequence = do
  status <- getFileStatus root
  when (fileOwner status == 0) $ fail (program ++ "'s runtime directory " ++ root ++ " belongs to root, so " ++ consequence)
  pure (show (fileOwner status), show (fileGroup status))

-- A secret on its way from root to the service's user.
data Carried = Carried FilePath BS.ByteString

instance ToJSON Carried where
  toJSON (Carried named content) = object ["name" .= named, "content" .= TE.decodeUtf8 (Base64.encode content)]

instance FromJSON Carried where
  parseJSON = withObject "secret" $ \o -> do
    content <- o .: "content"
    Carried <$> o .: "name" <*> either fail pure (Base64.decode (TE.encodeUtf8 content))

-- As root, reads the secrets, each a source and a name, for this program's
-- `stage` command, which writes them as the user of the runtime directory:
-- root writes nothing in a directory that this user owns.
carry :: String -> FilePath -> [(FilePath, FilePath)] -> IO ()
carry program root secrets = do
  (user, group) <- owner program root "no secrets were staged"
  contents <- forM secrets $ \(source, name) -> Carried name <$> BS.readFile source
  self <- getExecutablePath
  (status, _, errors) <- filterBytes "setpriv" ["--reuid", user, "--regid", group, "--clear-groups", self, "stage"] (BL.toStrict (encode contents))
  unless (status == ExitSuccess) $ fail ("the secrets were not staged: " ++ BC.unpack errors)

-- Writes the secrets on input into the directory, and removes every other
-- file there, but those that are hidden, as one that is being written.
stage :: FilePath -> IO ()
stage staged = do
  contents <- BS.getContents >>= either fail pure . eitherDecodeStrict'
  createDirectoryIfMissing False staged
  forM_ contents $ \(Carried named content) -> do
    target <- privateFile (staged </> named)
    write Atomic (Just 0o400) target content
  present <- filter (not . isPrefixOf ".") <$> listIfPresent staged
  forM_ present $ \file -> unless (file `elem` [named | Carried named _ <- contents]) (removeIfExists (staged </> file))
