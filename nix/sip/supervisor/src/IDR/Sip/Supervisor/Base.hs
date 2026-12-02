-- Runs a SIP gateway's Kamailio, and applies configuration and data changes
-- through Kamailio's RPC. A changed Kamailio starts as a new generation,
-- which takes over new traffic while the one it replaces drains; rtpengine
-- stays.
--
-- The directory holds the gateway's configuration: kamailio.cfg, the routing
-- script; gateway.cfg, its settings; gateway.json, the parties that the supervisor
-- turns into Kamailio's tables; and secrets, a line of "<source path> <name>"
-- for each secret that gateway.json refers to.
--
-- In $RUNTIME_DIRECTORY, owned by Kamailio's user: secrets, the copies of the
-- secrets; db, the tables; kamailio-<slot>, the files that each generation
-- starts with; kamailio.ctl, a link to the current one's RPC socket;
-- generations.json, the generations; switch, which one takes new traffic, for
-- the switch helper; and requested, what reload asks for: the
-- configuration's fingerprint and the supervisor that asks.
module IDR.Sip.Supervisor.Base
  ( Paths (..),
    paths,
    Slot (..),
    slots,
    slotPort,
    slotDirectory,
    slotRegistrations,
    peersDirectory,
    leasesDirectory,
    ngPort,
    dialogDatabase,
    key,
    save,
    saveText,
    decoded,
    sha256,
    seconds,
    alive,
    canonical,
    field,
    dbTable,
    trim,
    replaceLink,
  )
where

import Control.Monad (when)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.MAC.HMAC (HMAC (hmacGetDigest), hmac)
import Crypto.Random (getRandomBytes)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isSpace)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, write)
import IDR.Common.Log (trySync)
import Numeric (readHex, showHex)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.Posix.Files (createSymbolicLink, rename)
import System.Posix.Signals (nullSignal, signalProcess)
import System.Posix.Types (ProcessID)

-- The runtime directory, owned by Kamailio's user, and the state directory.
data Paths = Paths {runtime :: FilePath, state :: FilePath}

paths :: IO Paths
paths = Paths <$> getEnv "RUNTIME_DIRECTORY" <*> getEnv "STATE_DIRECTORY"

peersDirectory, leasesDirectory :: FilePath
peersDirectory = "/run/idr-mesh/peers"
leasesDirectory = "/run/idr-mesh/leases"

ngPort :: Int
ngPort = 2223

-- The gateway's Valkey database of Kamailio's dialogs.
dialogDatabase :: Int
dialogDatabase = 3

-- A Kamailio generation's place, with its own ports: one of `slots`.
newtype Slot = Slot Int deriving (Eq, Ord)

instance Show Slot where
  show (Slot number) = show number

instance ToJSON Slot where
  toJSON (Slot number) = toJSON number

-- Fails for a number that is no slot's.
instance FromJSON Slot where
  parseJSON value = do
    number <- parseJSON value
    if number >= 0 && number < length slots then pure (Slot number) else fail "no slot of a Kamailio generation"

-- Kamailio generations at a time.
slots :: [Slot]
slots = map Slot [0 .. 7]

-- A slot's first port of ten, from the first port of the gateway's
-- kamailioPorts.
slotPort :: Int -> Slot -> Int
slotPort first (Slot number) = first + 10 * number

slotDirectory :: Paths -> Slot -> FilePath
slotDirectory at slot = runtime at </> ("kamailio-" ++ show slot)

-- Where a slot's Kamailio keeps the registrations of clients, which stay
-- when the gateway restarts; the current one's is named in "registrations".
slotRegistrations :: Paths -> Slot -> FilePath
slotRegistrations at slot = state at </> ("registrations-" ++ show slot)

trim :: String -> String
trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- On failover the new gateway must understand existing Record-Route headers,
-- nonces and registered contacts. Derive separate printable keys for them.
key :: Paths -> Bool -> String -> IO Text
key at True name = do
  seed <- BS.readFile (runtime at </> "secrets" </> "sip-recovery-key")
  when (BS.length seed < 32) $ fail "The SIP recovery key must contain at least 32 bytes"
  let label = TE.encodeUtf8 ("idr-sip/" <> T.pack name)
  pure (T.take 32 (T.pack (show (hmacGetDigest (hmac seed label :: HMAC SHA256)))))
key at False name = do
  let file = state at </> name
  kept <- readOptionalFile file
  case kept of
    Just found -> pure (T.strip (TE.decodeUtf8 found))
    Nothing -> do
      random <- getRandomBytes 24 :: IO ByteString
      let made = T.take 32 (T.pack (concatMap (\byte -> pad (showHex byte "")) (BS.unpack random)))
      target <- privateFile file
      write Atomic (Just 0o600) target (TE.encodeUtf8 made)
      pure made
  where
    pad digits = replicate (2 - length digits) '0' ++ digits

saveText :: FilePath -> ByteString -> IO ()
saveText file content = do
  target <- privateFile file
  write Atomic Nothing target content

save :: (ToJSON a) => FilePath -> a -> IO ()
save file = saveText file . BL.toStrict . encode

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

alive :: ProcessID -> IO Bool
alive process = either (const False) (const True) <$> trySync (signalProcess nullSignal process)

-- An IPv6 address as Kamailio prints it (RFC 5952): no leading zeros, and
-- the longest run of zero groups shortened to ::.
canonical :: Text -> Text
canonical address
  | not (T.any (== ':') address) = address
  | otherwise = case best of
      Nothing -> T.intercalate ":" shown
      Just (start, size) -> T.intercalate ":" (take start shown) <> "::" <> T.intercalate ":" (drop (start + size) shown)
  where
    halves = T.splitOn "::" address
    part written = filter (/= "") (T.splitOn ":" written)
    front = part (head' halves)
    back = if length halves > 1 then part (last halves) else []
    groups = map number (front ++ replicate (8 - length front - length back) "0" ++ back) :: [Int]
    number written = case readHex (T.unpack written) of
      [(value, "")] -> value
      _ -> 0
    shown = map (\group -> T.pack (showHex group "")) groups
    -- The longest run of at least two zero groups, the first of equal ones.
    best = case sortOn (\(start, size) -> (Down size, start)) (runs 0 groups) of
      run : _ | snd run >= 2 -> Just run
      _ -> Nothing
    runs _ [] = []
    runs position remaining = case span (== 0) remaining of
      ([], _ : rest) -> runs (position + 1) rest
      (zeros, rest) -> (position, length zeros) : runs (position + length zeros) rest
    head' found = case found of
      first : _ -> first
      [] -> ""

-- Escapes a value for a db_text field.
field :: Maybe Text -> Text
field Nothing = ""
field (Just value) = T.concatMap escape value
  where
    escape '\\' = "\\\\"
    escape ':' = "\\:"
    escape '\n' = "\\n"
    escape '\r' = "\\r"
    escape '\t' = "\\t"
    escape character = T.singleton character

dbTable :: Text -> [[Maybe Text]] -> Text
dbTable header rows = T.unlines (header : map (T.intercalate ":" . map field) rows)

-- Points a link at a target, at once.
replaceLink :: FilePath -> FilePath -> IO ()
replaceLink target link = do
  let temporary = link ++ ".new"
  removeIfExists temporary
  createSymbolicLink target temporary
  rename temporary link
