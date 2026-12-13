module IDR.Mesh.Namespace
  ( Workload,
    serviceName,
    parseService,
    Handle (..),
    path,
    runtimeFile,
    available,
    run,
    output,
    json,
    tryRun,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..))
import IDR.Common.NetworkNamespace qualified as Net
import IDR.Common.Process (callChild, readChild, tryChild)
import IDR.Mesh.Common (readProcessJson)
import System.Exit (ExitCode)
import System.FilePath ((</>))

newtype Workload = Workload {serviceName :: String} deriving (Eq)

parseService :: String -> Either String Workload
parseService name
  | name `notElem` ["", ".", ".."] && '/' `notElem` name && '\0' `notElem` name =
      Right (Workload name)
  | otherwise = Left "Invalid mesh service name"

instance FromJSON Workload where
  parseJSON value = parseJSON value >>= either fail pure . parseService

instance ToJSON Workload where
  toJSON = toJSON . serviceName

newtype Handle = Pinned Workload

path :: Handle -> FilePath
path (Pinned ns) = runtimeFile ns "namespace"

-- A workload's runtime directory also holds its WireGuard port.
runtimeFile :: Workload -> FilePath -> FilePath
runtimeFile ns name = "/run/idr-mesh-netns" </> serviceName ns </> name

publicName :: Handle -> FilePath
publicName (Pinned ns) = "/run/netns/idr-mesh-" ++ serviceName ns

pin :: Handle -> Net.Pin
pin h = Net.Pin (path h) (publicName h)

available :: Handle -> IO Bool
available = Net.available . pin

enter :: Handle -> [String] -> [String]
enter ns command = ["--net=" ++ path ns, "--"] ++ command

run :: Handle -> [String] -> IO ()
run ns = callChild "nsenter" . enter ns

output :: Handle -> [String] -> IO String
output ns command = readChild "nsenter" (enter ns command)

json :: (FromJSON a) => Handle -> [String] -> IO a
json ns = readProcessJson "nsenter" . enter ns

-- Run a command with standard input and return its status and output.
tryRun :: Handle -> [String] -> String -> IO (ExitCode, String, String)
tryRun ns command = tryChild "nsenter" (enter ns command)
