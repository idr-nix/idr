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
import Data.Aeson (FromJSON (..), Value, eitherDecodeStrict', withObject, (.!=), (.:), (.:?))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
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
deviceAddresses device = do
  -- Not through a child that closes every descriptor: that takes minutes under
  -- a service's limit, which this program leaves to the programs it starts.
  (status, shown) <- outputOf "ip" ["-json", "address", "show", "dev", device]
  pure $ case (status, eitherDecodeStrict' shown) of
    (ExitSuccess, Right (first : _)) -> fromMaybe [] (parseMaybe usable first)
    _ -> []
  where
    usable :: Value -> Parser [Text]
    usable = withObject "link" $ \o -> do
      found <- o .:? "addr_info" .!= []
      mapMaybe id <$> mapM address found
    address = withObject "address" $ \o -> do
      scope <- o .: "scope" :: Parser Text
      tentative <- o .:? "tentative" .!= False
      local <- o .: "local"
      pure (if scope == "global" && not tentative then Just local else Nothing)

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

-- The mesh address, and for each family the host's public address and the
-- workload's address on the link that the host forwards it to.
data Network = Network {mesh :: Text, link4 :: Maybe Text, link6 :: Maybe Text, public :: Public}

-- The workload's addresses, once the mesh has given them.
addresses :: IO Network
addresses = wait (120 :: Int)
  where
    wait left = do
      meshes <- ipv6 <$> deviceAddresses meshDevice
      link <- deviceAddresses publishDevice
      known <- publicAddresses
      let linked family address = isNothing (address known) || isJust (family link)
      case meshes of
        Just found
          | isJust (public4 known) || isJust (public6 known),
            linked ipv4 public4,
            linked ipv6 public6 ->
              pure (Network found (public4 known >> ipv4 link) (public6 known >> ipv6 link) known)
        _
          | left <= 0 -> fail "the workload has no mesh address, the host no public address, or the workload no link address for it"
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
