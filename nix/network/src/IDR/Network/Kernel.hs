{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Pass the pinned namespace to commands that change network state.
module IDR.Network.Kernel where

import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.Maybe (fromMaybe)
import IDR.Common.File qualified as File
import IDR.Common.NetworkNamespace qualified as NS
import IDR.Common.Process
import IDR.Common.State (decodeJson, encodeState)
import IDR.Netlink (inNamespace)
import IDR.Network.Config
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

runtime :: FilePath
runtime = "/run/idr-network"

pin :: Namespace -> Maybe NS.Pin
pin ns = NS.Pin ns.path <$> ns.public

ensureNamespace :: Namespace -> IO ()
ensureNamespace ns = case pin ns of
  Just p -> NS.create p
  Nothing -> do
    found <- NS.available (NS.Pin ns.path "")
    unless found (fail ("Namespace not available: " ++ ns.path))

field :: (FromJSON a) => Object -> Key -> Maybe a
field fields key = parseMaybe (.: key) fields

value :: (FromJSON a) => Object -> Key -> a -> a
value fields key fallback = fromMaybe fallback (field fields key)

state :: (ToJSON a) => String -> a -> IO ()
state key payload = do
  dest <- File.privateFile (runtime </> key)
  File.write File.Atomic (Just 0o644) dest (encodeState 1 payload)

enter :: Namespace -> [String] -> [String]
enter ns args = ["--net=" ++ ns.path, "--"] ++ args

attempt :: Namespace -> [String] -> String -> IO (ExitCode, String, String)
attempt ns args = tryChild "nsenter" (enter ns args)

feed :: Namespace -> [String] -> String -> IO String
feed ns args input = do
  (code, out, err) <- attempt ns args input
  unless (code == ExitSuccess) $
    fail (ns.path ++ ": " ++ unwords args ++ ": " ++ take 1000 err)
  pure out

run :: Namespace -> [String] -> IO ()
run ns args = () <$ feed ns args ""

ip :: Namespace -> [String] -> IO ()
ip ns args = run ns ("ip" : args)

json :: (FromJSON a) => Namespace -> [String] -> IO a
json ns args = do
  (code, out, err) <- filterBytes "nsenter" (enter ns args) BS.empty
  let label = ns.path ++ ": " ++ unwords args
  unless (code == ExitSuccess) (fail (label ++ ": " ++ B.unpack (BS.take 1000 err)))
  decodeJson label out

familyFlag :: Family -> String
familyFlag V4 = "-4"
familyFlag V6 = "-6"

ownedGroup :: String
ownedGroup = "4272"

assignedGroup :: String
assignedGroup = "4273"

-- /proc/sys/net shows the network namespace of the thread that opens it.
sysctls :: Namespace -> [String] -> IO [String]
sysctls ns keys = inNamespace ns.path (mapM (fmap (B.unpack . B.strip) . B.readFile . ("/proc/sys" </>)) keys)

sysctl :: Namespace -> String -> String -> IO ()
sysctl ns key desired = do
  old <- sysctls ns [key]
  when (old /= [desired]) $ run ns ["sysctl", "-qw", key ++ "=" ++ desired]
