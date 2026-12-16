{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- What attached instances trust, for the callers that attach them. The
-- certificates lie in directories named by the hash of their content, which
-- never change and which attachments share. A file per attachment names its
-- current one. The issuer of a certificate keeps its predecessor until each
-- instance reports the new one, and only the caller knows which processes
-- have read it.
module IDR.Mesh.Netd.Trust (bundles, publish, adopt, sweep) where

import Control.Monad (forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hashFinalize, hashInit, hashUpdates)
import Data.Aeson
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as Text
import GHC.Generics (Generic)
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Common
import IDR.Mesh.Identity (serviceIdText)
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Netd.Shared qualified as Shared
import MAlonzo.Code.IDR.Mesh.Foreign qualified as Kernel
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, removePathForcibly, renameDirectory)
import System.FilePath (takeDirectory, (</>))

data View = View
  { -- A new one each time that the files gain a certificate, also one that
    -- they had before, so that a late confirmation counts for nothing else.
    generation :: Text,
    directory :: FilePath,
    -- Each process trusts all that the directory holds.
    adopted :: Bool,
    -- Values, as "<service id>/<name>", that the agent has not delivered.
    missing :: [Text],
    -- The fingerprints, by value, in the directory, and among them those that
    -- each process trusts, which the instance reports.
    certificates :: Map Text [Text],
    confirmed :: Map Text [Text]
  }
  deriving (Eq, Generic)

instance ToJSON View

instance FromJSON View

-- See `encodeState`.
viewVersion :: Int
viewVersion = 1

-- On disk, and emptied at boot. Publishing and sweeping exclude each other
-- by this name.
bundles :: FilePath
bundles = "/var/lib/idr-mesh/bundles"

type Report = Map Text [Text] -> IO ()

-- The files are in place before the view names them, and what the instance no
-- longer relies on leaves its report before that.
publish :: A.Key -> Inventory.Service -> [Shared.Trusted] -> Report -> IO ()
publish k service trusted report
  | null wanted = report Map.empty >> removeIfExists (A.trustFile k)
  | otherwise = do
      files <- Shared.trustFiles trusted
      previous <- readState viewVersion (A.trustFile k)
      let path = bundles </> digest files
          current = Shared.certificateNames trusted
          before field = foldMap (entries . field) previous
          next = entries current
          common = Kernel.commonAfter () (==) (before certificates) (before confirmed) next
          relied = Map.fromListWith (flip (++)) [(value, [certificate]) | (value, certificate) <- common]
      name <- case previous of
        Just v | Kernel.continues () (==) (before certificates) (before confirmed) next -> pure (generation v)
        _ -> T.strip <$> Text.readFile "/proc/sys/kernel/random/uuid"
      let view =
            View
              { generation = name,
                directory = path,
                adopted = Kernel.adopted () (==) next common,
                missing = filter (`Map.notMember` current) wanted,
                certificates = current,
                confirmed = relied
              }
      present <- doesDirectoryExist path
      unless present $ do
        let staged = bundles </> ".new"
        removePathForcibly staged
        forM_ (Map.toList files) $ \(file, contents) -> do
          createDirectoryIfMissing True (takeDirectory (staged </> file))
          atomicWriteWithMode 0o444 (staged </> file) contents
        renameDirectory staged path
      report relied
      unless (previous == Just view) $ atomicWritePrivate (A.trustFile k) (encodeState viewVersion view)
  where
    wanted = [serviceIdText owner <> "/" <> name | (owner, name) <- Set.toList (Shared.trusts service)]

entries :: Map Text [Text] -> [(Text, Text)]
entries values = [(value, certificate) | (value, certificates') <- Map.toList values, certificate <- certificates']

digest :: Map FilePath ByteString -> FilePath
digest files = show (hashFinalize (hashUpdates hashInit (concatMap framed (Map.toList files))) :: Digest SHA256)
  where
    framed (path, contents) = [BL.toStrict (encode (path, BS.length contents)), contents]

-- Reports the certificates of the caller's generation, which must still be
-- the current one. The view changes last: until then, the caller confirms
-- again.
adopt :: A.Key -> Text -> Report -> IO ()
adopt k name report = do
  view <- readState viewVersion (A.trustFile k) >>= maybe (fail "The attachment trusts no peer's certificates") pure
  unless (generation view == name) $ fail "The attachment's trusted certificates have changed"
  unless (adopted view) $ do
    report (certificates view)
    atomicWritePrivate (A.trustFile k) (encodeState viewVersion view {adopted = True, confirmed = certificates view})

-- Removes the directories that no attachment names any more.
sweep :: IO ()
sweep = do
  stored <- listIfPresent bundles
  unless (null stored) $ do
    views <- A.listing >>= traverse (readState viewVersion . A.trustFile)
    let used = Set.fromList (map directory (catMaybes views))
    forM_ stored $ \name ->
      when (Set.notMember (bundles </> name) used && not ("." `isPrefixOf` name)) $
        removePathForcibly (bundles </> name)
