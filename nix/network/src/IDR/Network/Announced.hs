{-# LANGUAGE NoFieldSelectors #-}

-- WireGuard interfaces that come and go while this daemon runs, in namespaces
-- that another program owns. That program announces each with a file. It
-- replaces the file when the peers need another look, and removes it with the
-- interface.
module IDR.Network.Announced (interfaces, watch) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (forM, forever)
import Data.Aeson
import Data.ByteString.Char8 qualified as B
import Data.List (isPrefixOf, isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes)
import IDR.Common.State (readState)
import IDR.Network.Config
import IDR.Network.Kernel (runtime)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FilePath ((</>))
import System.INotify

data Announcement = Announcement {namespace :: FilePath, interface :: Device}

instance FromJSON Announcement where
  parseJSON = withObject "announced WireGuard interface" $ \o ->
    Announcement <$> o .: "namespace" <*> o .: "interface"

directory :: FilePath
directory = runtime </> "wireguard"

-- No declared namespace has a slash in its name.
nameOf :: FilePath -> Name
nameOf file = Name ("wireguard/" ++ file)

-- Its owner keeps the size of the device. Only peers on a path with headers
-- of its own get a smaller route.
interfaces :: IO (Map Name (Namespace, WireGuardMTU))
interfaces = do
  createDirectoryIfMissing False directory
  files <- filter (\f -> ".json" `isSuffixOf` f && not ("." `isPrefixOf` f)) <$> listDirectory directory
  fmap (M.fromList . catMaybes) . forM files $ \file -> do
    found <- readState 1 (directory </> file)
    pure $ do
      Announcement path device <- found
      let name = nameOf file
          target = WireGuardMTU {namespace = name, interface = device, transportNamespace = name, fallbackMTU = Nothing, maxPathMTU = 65535, adaptive = False}
      pure (name, (bare path, target))

-- Nothing stands for all of them, after lost notifications.
watch :: (Maybe Name -> IO ()) -> IO a
watch changed = bracket initINotify killINotify $ \inotify -> do
  createDirectoryIfMissing False directory
  _ <- addWatch inotify [MoveIn, Delete] (B.pack directory) $ \event -> case event of
    MovedIn {filePath} -> changed (Just (nameOf (B.unpack filePath)))
    Deleted {filePath} -> changed (Just (nameOf (B.unpack filePath)))
    _ -> changed Nothing
  forever (threadDelay maxBound)
