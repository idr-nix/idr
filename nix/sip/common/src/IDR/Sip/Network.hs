-- The addresses of a SIP gateway's workload.
module IDR.Sip.Network
  ( Network (..),
    Public (..),
    meshDevice,
    publishDevice,
    deviceAddresses,
    ipv4,
    ipv6,
    publicAddresses,
    addresses,
    bracket',
    ownProgram,
    outputOf,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Data.Aeson (FromJSON (..), Value, eitherDecodeStrict', withObject, (.!=), (.:?))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (trySync)
import IDR.Common.MeshValue (thisVersion)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.IO (hClose)
import System.Process (CreateProcess (..), StdStream (..), cleanupProcess, createProcess, proc, waitForProcess)

meshDevice, publishDevice :: String
meshDevice = "idr-mesh"
publishDevice = "idr-publish"

-- Global addresses of a device in the workload's namespace.
deviceAddresses :: String -> IO [Text]
deviceAddresses device = localAddresses ["dev", device]

-- Read the kernel's spelling, also for a configured IPv6 address written
-- in full. Ignore addresses that are still awaiting duplicate detection.
localAddresses :: [String] -> IO [Text]
localAddresses selector = do
  -- Not through a child that closes every descriptor: that takes minutes under
  -- a service's limit, which this program leaves to the programs it starts.
  (status, shown) <- outputOf "ip" (["-json", "address", "show"] ++ selector)
  pure $ case (status, eitherDecodeStrict' shown :: Either String [Value]) of
    (ExitSuccess, Right devices) -> concatMap (fromMaybe [] . parseMaybe usable) devices
    _ -> []
  where
    usable :: Value -> Parser [Text]
    usable = withObject "link" $ \o -> do
      found <- o .:? "addr_info" .!= []
      catMaybes <$> mapM address found
    address = withObject "address" $ \o -> do
      -- Some iproute2 releases leave an empty object for an address that
      -- the "to" selector skipped.
      scope <- o .:? "scope" :: Parser (Maybe Text)
      tentative <- o .:? "tentative" .!= False
      local <- o .:? "local"
      pure (if scope == Just "global" && not tentative then local else Nothing)

ipv4, ipv6 :: [Text] -> Maybe Text
ipv4 = listToMaybe . filter (not . T.any (== ':'))
ipv6 = listToMaybe . filter (T.any (== ':'))

data Public = Public {public4 :: Maybe Text, public6 :: Maybe Text}

newtype Host = Host [Text]

instance FromJSON Host where
  parseJSON = withObject "host" $ \o -> thisVersion o >> (Host <$> o .:? "publicAddresses" .!= [])

-- The host's public addresses, which the mesh shares with publishing
-- workloads, one of each family.
publicAddresses :: IO Public
publicAddresses = do
  written <- readOptionalFile "/run/idr-mesh/host/addresses.json"
  let listed = case written >>= either (const Nothing) Just . eitherDecodeStrict' of
        Just (Host found) -> found
        Nothing -> []
  pure (Public (ipv4 listed) (ipv6 listed))

-- For each external family, the advertised address and the local socket
-- address. A private attachment binds its advertised address directly.
data Network = Network {mesh :: Text, link4 :: Maybe Text, link6 :: Maybe Text, public :: Public}

-- Wait for both the mesh and the external network. In private mode the
-- attachment may come up later, including when a standby takes ownership.
addresses :: [Text] -> IO Network
addresses private = wait (120 :: Int)
  where
    wait left = do
      meshes <- ipv6 <$> deviceAddresses meshDevice
      (known, link) <-
        if null private
          then (,) <$> publicAddresses <*> deviceAddresses publishDevice
          else do
            bound <- mapM (\addr -> listToMaybe <$> localAddresses ["to", T.unpack addr]) private
            let found = catMaybes bound
            pure (Public (ipv4 private) (ipv6 private), found)
      let linked family address = isNothing (address known) || isJust (family link)
      case meshes of
        Just found
          | isJust (public4 known) || isJust (public6 known),
            linked ipv4 public4,
            linked ipv6 public6 ->
              pure (Network found (public4 known >> ipv4 link) (public6 known >> ipv6 link) known)
        _
          | left <= 0 -> fail "the SIP gateway is missing its mesh address or an external address it needs to bind"
          | otherwise -> threadDelay 1000000 >> wait (left - 1)

-- An address as a URI's host.
bracket' :: Text -> Text
bracket' address = if T.any (== ':') address then "[" <> address <> "]" else address

-- The path of this program as its service starts it, by which a running one
-- tells a new version of itself, and starts that.
ownProgram :: IO FilePath
ownProgram = lookupEnv "IDR_SIP_PROGRAM" >>= maybe getExecutablePath pure

-- What a program prints, as the bytes that it prints, and its status: a
-- failure when it could not be started. The program gets no input, and its
-- errors go where this program's go.
outputOf :: FilePath -> [String] -> IO (ExitCode, ByteString)
outputOf program arguments = either (const (ExitFailure 127, BS.empty)) id <$> trySync run
  where
    run = bracket (createProcess (proc program arguments) {std_in = NoStream, std_out = CreatePipe}) cleanupProcess $ \(_, out, _, child) -> do
      printed <- maybe (pure BS.empty) (\handle -> BS.hGetContents handle <* hClose handle) out
      status <- waitForProcess child
      pure (status, printed)
