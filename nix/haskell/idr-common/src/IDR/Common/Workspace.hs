-- The runner of local and lab VMs passes the workspace ID to the guest as a
-- system credential. The ID is part of every address in the network of those
-- VMs. Another machine has no such credential.
module IDR.Common.Workspace (Workspace, current, place) where

import Control.Monad (unless)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (isHexDigit)
import IDR.Common.File (optionalFile)
import System.Environment (lookupEnv)
import System.FilePath ((</>))

data Workspace = Workspace Int Int

-- The unit imports the credential idr.workspace-id.
current :: IO (Maybe Workspace)
current = do
  credentials <- lookupEnv "CREDENTIALS_DIRECTORY"
  case credentials of
    Nothing -> pure Nothing
    Just directory -> optionalFile $ do
      text <- BC.unpack . BC.strip <$> BS.readFile (directory </> "idr.workspace-id")
      unless (length text == 8 && all isHexDigit text) (fail "Invalid workspace ID")
      pure (Workspace (read ("0x" ++ take 4 text)) (read ("0x" ++ drop 4 text)))

-- Takes the eight groups of an IPv6 address that has the /48 of the VM
-- network and ends in a machine ID.
place :: Workspace -> [Int] -> [Int]
place (Workspace high low) groups = take 3 groups ++ [high, low] ++ drop 5 groups
