-- As root, reads the listed secrets for stage, which writes them as
-- Kamailio's user: root writes nothing in a directory that user owns.
module IDR.Sip.Supervisor.Secrets
  ( secrets,
    stage,
  )
where

import Control.Monad (forM, forM_, unless)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, removeIfExists, write)
import IDR.Common.Process (filterBytes)
import IDR.Sip.Supervisor.Base
import System.Directory (createDirectoryIfMissing)
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (fileGroup, fileOwner, getFileStatus)

-- A secret on its way from root to Kamailio's user: its source, the name of
-- its copy, and its content.
data Carried = Carried FilePath FilePath BS.ByteString

instance ToJSON Carried where
  toJSON (Carried source name content) = object ["source" .= source, "name" .= name, "content" .= TE.decodeUtf8 (Base64.encode content)]

instance FromJSON Carried where
  parseJSON = withObject "secret" $ \o -> do
    content <- o .: "content"
    Carried <$> o .: "source" <*> o .: "name" <*> either fail pure (Base64.decode (TE.encodeUtf8 content))

secrets :: FilePath -> IO ()
secrets from = do
  paths' <- paths
  status <- getFileStatus (runtime paths')
  listed <- T.lines . TE.decodeUtf8 <$> BS.readFile (from </> "secrets")
  let named = [(T.unpack source, T.unpack (T.drop 1 name)) | line <- listed, (source, name) <- [T.breakOn " " line], not (T.null name)]
  contents <- forM named $ \(source, name) -> Carried source name <$> BS.readFile source
  self <- getExecutablePath
  (staged, _, errors) <- filterBytes "setpriv" ["--reuid", show (fileOwner status), "--regid", show (fileGroup status), "--clear-groups", self, "stage"] (BL.toStrict (encode contents))
  unless (staged == ExitSuccess) $ fail ("the secrets were not staged: " ++ BC.unpack errors)

-- Stages the secrets on input: their copies, and which source each is of.
stage :: IO ()
stage = do
  paths' <- paths
  contents <- BS.getContents >>= either fail pure . eitherDecodeStrict'
  let staged = runtime paths' </> "secrets"
  createDirectoryIfMissing False staged
  forM_ contents $ \(Carried _ name content) -> do
    target <- privateFile (staged </> name)
    write Atomic (Just 0o400) target content
  saveText (runtime paths' </> "secrets-map") (TE.encodeUtf8 (T.intercalate "\n" [T.pack (source ++ " " ++ name) | Carried source name _ <- contents]))
  present <- filter (not . isPrefixOf ".") <$> listIfPresent staged
  forM_ present $ \name -> unless (name `elem` [kept | Carried _ kept _ <- contents]) (removeIfExists (staged </> name))
