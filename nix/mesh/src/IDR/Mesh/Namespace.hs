{-# LANGUAGE CApiFFI #-}

module IDR.Mesh.Namespace
  ( Workload,
    serviceName,
    parseService,
    Handle (..),
    path,
    runtimeFile,
    available,
    run,
    runHere,
    tryRun,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), ToJSON (..))
import Foreign.C.Error (throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CUInt (..))
import IDR.Common.NetworkNamespace qualified as Net
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.Process (CreateProcess, proc, readCreateProcessWithExitCode, waitForProcess, withCreateProcess)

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

-- The child enters the namespace. Haskell code must not, see idr-netlink.
enter :: Handle -> [String] -> [String]
enter ns command = ["nsenter", "--net=" ++ path ns, "--"] ++ command

run :: Handle -> [String] -> IO ()
run ns = runHere . enter ns

runHere :: [String] -> IO ()
runHere command = do
  spec <- light command
  status <- withCreateProcess spec (\_ _ _ child -> waitForProcess child)
  unless (status == ExitSuccess) $ fail (unwords command ++ " failed (" ++ show status ++ ")")

-- Run a command with standard input and return its status and output.
tryRun :: Handle -> [String] -> String -> IO (ExitCode, String, String)
tryRun ns command input = do
  spec <- light (enter ns command)
  readCreateProcessWithExitCode spec input

-- A transport takes several children. Closing every descriptor in the child
-- needs a fork, which copies netd's page tables each time. Closing them on
-- exec leaves the start to posix_spawn. A descriptor that another thread
-- opens meanwhile can reach a child, which lives for milliseconds.
light :: [String] -> IO CreateProcess
light [] = fail "Missing command"
light (program : args) = do
  throwErrnoIfMinus1_ "close_range" (closeRange 3 maxBound onExec)
  pure (proc program args)

foreign import capi unsafe "unistd.h close_range" closeRange :: CUInt -> CUInt -> CInt -> IO CInt

foreign import capi "linux/close_range.h value CLOSE_RANGE_CLOEXEC" onExec :: CInt
