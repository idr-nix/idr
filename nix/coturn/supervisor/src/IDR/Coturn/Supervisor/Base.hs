-- Runs a coturn gateway's turnserver in generations. A changed configuration
-- starts a new generation in a free slot, with ports of its own, which takes
-- the new traffic that the switch sends it; the generations that it replaced
-- keep their allocations, and stop once these have ended.
--
-- The configuration directory holds coturn.json, the gateway's settings, and
-- secrets, a line of "<source path> <name>" for each secret that they name.
--
-- In $RUNTIME_DIRECTORY, owned by the gateway's user and kept while the
-- supervisor restarts: secrets, the copies of the secrets; slot-<n>, the
-- configuration that each generation starts with; generations.json, the
-- generations; switch, which one takes new traffic, for the switch helper;
-- requested and answer.json, what reload asks for and what it got; and
-- status.json and metrics.prom.
module IDR.Coturn.Supervisor.Base
  ( Paths (..),
    paths,
    Slot (..),
    slotsOf,
    SlotPort (..),
    slotPort,
    slotDirectory,
    secretsDirectory,
    switchApplied,
    ownProgram,
    save,
    decoded,
    sha256,
    seconds,
    microseconds,
    trim,
    stripLineEnd,
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict')
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.Log (trySync)
import IDR.Coturn.Supervisor.Settings (Gateway (..))
import IDR.Sip.Stored (store)
import System.Environment (getEnv, getExecutablePath, lookupEnv)
import System.FilePath (takeFileName, (</>))

-- The runtime directory, owned by the gateway's user, and the state directory.
data Paths = Paths {runtime :: FilePath, state :: FilePath}

paths :: IO Paths
paths = Paths <$> getEnv "RUNTIME_DIRECTORY" <*> getEnv "STATE_DIRECTORY"

-- A generation's place, with ports of its own: one of the gateway's slots.
newtype Slot = Slot Int deriving (Eq, Ord)

instance Show Slot where
  show (Slot number) = show number

instance ToJSON Slot where
  toJSON (Slot number) = toJSON number

instance FromJSON Slot where
  parseJSON value = do
    number <- parseJSON value
    if number >= 0 then pure (Slot number) else fail "no slot of a coturn generation"

-- The gateway's slots; others, of a gateway that had more, are not among them.
slotsOf :: Gateway -> [Slot]
slotsOf gateway = map Slot [0 .. slotCount gateway - 1]

-- A generation's ports, each at its offset among the slot's eight.
data SlotPort = Listening | TlsListening | Prometheus | Cli

-- From the first port of the slots that a generation started with, which
-- stays its own when the gateway's changes.
slotPort :: Int -> Slot -> SlotPort -> Int
slotPort base (Slot number) port = base + 8 * number + offset port
  where
    offset Listening = 0
    offset TlsListening = 1
    offset Prometheus = 2
    offset Cli = 3

slotDirectory :: Paths -> Slot -> FilePath
slotDirectory at slot = runtime at </> ("slot-" ++ show slot)

secretsDirectory :: Paths -> FilePath
secretsDirectory at = runtime at </> "secrets"

-- What the switch helper applied, in its own runtime directory.
switchApplied :: Paths -> FilePath
switchApplied at = "/run" </> (takeFileName (dropSlash (runtime at)) ++ "-switch") </> "applied"
  where
    dropSlash = reverse . dropWhile (== '/') . reverse

-- The path of this program as its service starts it, by which a running one
-- tells a new version of itself, and starts that.
ownProgram :: IO FilePath
ownProgram = lookupEnv "IDR_COTURN_PROGRAM" >>= maybe getExecutablePath pure

save :: (ToJSON a) => FilePath -> a -> IO ()
save = store

-- A file's JSON, also behind a link, or nothing when there is no such file
-- or it holds none.
decoded :: (FromJSON a) => FilePath -> IO (Maybe a)
decoded file = do
  read' <- trySync (BS.readFile file)
  pure $ case read' of
    Right content -> either (const Nothing) Just (eitherDecodeStrict' content)
    _ -> Nothing

sha256 :: ByteString -> Text
sha256 content = T.pack (show (hash content :: Digest SHA256))

seconds :: IO Integer
seconds = floor <$> getPOSIXTime

microseconds :: IO Integer
microseconds = floor . (* 1000000) <$> getPOSIXTime

trim :: String -> String
trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- A secret's content without the line end that files of one line have.
stripLineEnd :: Text -> Text
stripLineEnd = T.dropWhileEnd (`elem` ['\n', '\r'])
