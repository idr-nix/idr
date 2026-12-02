-- Installs a generation's secrets and dynamic resources where Envoy reads
-- them.
module IDR.Envoy.Supervisor.Install
  ( install,
    accept,
  )
where

import Control.Monad (forM, forM_, unless, when)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), Value (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (readOptionalFile, removeIfExists)
import IDR.Envoy.Supervisor.Admin (Statistics)
import IDR.Envoy.Supervisor.Applied
import IDR.Envoy.Supervisor.Runtime
import IDR.Envoy.Supervisor.Signer qualified as Signer
import System.Directory (createDirectoryIfMissing, doesPathExist)
import System.FilePath (takeFileName, (</>))

-- A versioned secret is also installed under the name of its content, so that
-- the resources that name it change with it.
data Renamed = Renamed {from :: FilePath, to :: FilePath}

-- The name is salted, so that it reveals nothing about a guessable secret.
versioned :: Runtime -> FilePath -> IO Renamed
versioned (Runtime run) staged = do
  let salt = run </> "salt"
  existing <- readOptionalFile salt
  salted <- case existing of
    Just bytes -> pure bytes
    Nothing -> do
      bytes <- getRandomBytes 32
      put bytes salt
      pure bytes
  content <- BS.readFile staged
  let file = takeFileName staged
  pure (Renamed file (file ++ "-" ++ T.unpack (T.take 16 (sha256 (salted <> content)))))

-- A generation's resources with the versioned secrets' names.
resourcesOf :: FilePath -> FilePath -> [Renamed] -> IO [Value]
resourcesOf file secrets names = do
  text <- TE.decodeUtf8 <$> BS.readFile file
  let quoted name = "\"" <> T.pack (secrets </> name) <> "\""
      renamed = foldl (\written name -> T.replace (quoted (from name)) (quoted (to name)) written) text names
  Unversioned found <- either (fail . ((file ++ ": ") ++)) pure (eitherDecodeStrict' (TE.encodeUtf8 renamed))
  pure found

-- Installs a discovery response, also when unchanged, so that Envoy reads it
-- again: it may have refused it before. Its version is of exactly these
-- resources, which the admin interface reports once Envoy has applied them.
installResources :: [Value] -> FilePath -> IO ()
installResources found target =
  put (BL.toStrict (encode (object ["version_info" .= T.take 16 (sha256 (BL.toStrict (encode found))), "resources" .= found]))) target

nameOf :: Value -> Maybe Text
nameOf (Object resource) | Just (String name) <- KM.lookup "name" resource = Just name
nameOf _ = Nothing

-- Installs the staged secrets and the dynamic resources, which Envoy watches,
-- and the bootstrap and command that a new Envoy starts with. Envoy loads
-- resources only after those they refer to: secrets first, then clusters,
-- route tables and listeners. For a running Envoy that applies them, with its
-- statistics from before, each step waits until it has applied the previous
-- one, and removed clusters that it had accepted stay until no route table
-- uses them.
install :: Runtime -> FilePath -> Maybe Statistics -> IO ()
install run@(Runtime root) directory before = do
  let live = isJust before
      staged = root </> "staged"
      secrets = root </> "secrets"
      xds = root </> "xds"
      wait kinds = when live (applied run kinds before (Just directory))
  forM_ [secrets, xds </> "listeners", xds </> "clusters", xds </> "secrets", xds </> "routes"] (createDirectoryIfMissing True)
  kinds <- listed directory
  let renamable = [name secret | secret <- kinds, kind secret == Versioned]
  present <- files staged
  names <- mapM (versioned run) [file | file <- present, takeFileName file `elem` renamable]
  forM_ present $ \file -> replace file (secrets </> takeFileName file)
  forM_ names $ \name -> replace (staged </> from name) (secrets </> to name)
  Signer.stageSettings run directory
  -- Each route table and secret in a directory of its own.
  let named kinds' file = do
        found <- files (directory </> "xds" </> kinds')
        forM_ found $ \resource -> do
          let target = xds </> kinds' </> takeFileName resource
          createDirectoryIfMissing True target
          resources' <- resourcesOf (resource </> file) secrets names
          installResources resources' (target </> file)
  named "secrets" "secret.json"
  clusters <- resourcesOf (directory </> "xds" </> "clusters" </> "cds.json") secrets names
  let cds = xds </> "clusters" </> "cds.json"
      accepted = root </> "accepted-clusters.json"
  kept <-
    if live
      then do
        earlier <- readOptionalFile accepted
        case earlier of
          Nothing -> pure []
          Just bytes -> do
            Response _ had <- either (fail . ((accepted ++ ": ") ++)) pure (eitherDecodeStrict' bytes)
            pure [cluster | cluster <- had, nameOf cluster `notElem` map nameOf clusters]
      else do
        -- A new Envoy has only these; its start records them.
        removeIfExists accepted
        pure []
  installResources (clusters ++ kept) cds
  -- Route tables may use these from now on, also if a later step fails.
  wait [Clusters]
  when live (accept run)
  named "routes" "route.json"
  listeners <- resourcesOf (directory </> "xds" </> "listeners" </> "lds.json") secrets names
  installResources listeners (xds </> "listeners" </> "lds.json")
  wait everything
  installResources clusters cds
  -- No route table uses the others any more, whose secrets go next.
  when live (accept run)
  forM_ [("secrets", "secret.json"), ("routes", "route.json")] $ \(kinds', file) -> do
    found <- files (xds </> kinds')
    forM_ found $ \resource -> do
      stays <- doesPathExist (directory </> "xds" </> kinds' </> takeFileName resource)
      -- The directory stays: Envoy may still watch it for a draining
      -- listener, and would not see it again once recreated.
      unless stays (removeIfExists (resource </> file))
  installed <- files secrets
  stale <- forM installed $ \file -> do
    let name' = takeFileName file
    isStaged <- doesPathExist (staged </> name')
    pure [file | not isStaged, name' `notElem` map to names]
  mapM_ removeIfExists (concat stale)
  forM_ ["envoy.json", "command"] $ \file -> replace (directory </> file) (root </> file)
  -- The certificate signer's settings, which it reads as it answers.
  signs <- doesPathExist (directory </> "signer.json")
  if signs
    then replace (directory </> "signer.json") (root </> "signer.json")
    else removeIfExists (root </> "signer.json")

-- Remembers the installed clusters once Envoy has applied them: a later
-- deployment keeps those it removes until no route table uses them.
accept :: Runtime -> IO ()
accept (Runtime root) = do
  installed <- BS.readFile (root </> "xds" </> "clusters" </> "cds.json")
  put installed (root </> "accepted-clusters.json")

-- A generation's discovery response, which has no version yet.
newtype Unversioned = Unversioned [Value]

instance FromJSON Unversioned where
  parseJSON = withObject "discovery response" $ \o -> Unversioned <$> o .: "resources"
