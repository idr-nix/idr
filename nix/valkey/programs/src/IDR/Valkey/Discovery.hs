-- What a member finds out before it starts: its own mesh address, which
-- primary the Sentinels of the service name, and whether its directory
-- holds data.
module IDR.Valkey.Discovery
  ( Endpoint (..),
    Answer (..),
    ownHost,
    founder,
    ownAddress,
    awaitOwnAddress,
    peerFields,
    otherMembers,
    askSentinel,
    answers,
    best,
    classify,
    firstCopyPath,
    firstCopyPending,
    dataFound,
    snapshotPath,
    snapshotHolds,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Data.Aeson (withObject, (.:))
import Data.Aeson qualified as A
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString.Char8 qualified as BC
import Data.IP (IPv6, toIPv6w)
import Data.List (isSuffixOf, nub, sortOn)
import Data.Maybe (catMaybes, isJust, mapMaybe)
import Data.Ord (Down (..))
import IDR.Common.File (optionalFile, readOptionalFile)
import IDR.Common.Log (logLine)
import IDR.Common.State qualified as State
import IDR.Valkey.Declaration
import IDR.Valkey.Kernel.Types qualified as K
import IDR.Valkey.Resp
import Numeric (readHex)
import System.Directory (doesFileExist, getFileSize)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (takeBaseName, takeDirectory, (</>))
import System.Posix.Files (getSymbolicLinkStatus)
import System.Process (readProcessWithExitCode)
import Text.Read (readMaybe)

-- Sentinel persists the primary and its peers. Use the same name in
-- monitor, announce and replicaof even when every member is renumbered.
ownHost :: Declaration -> IO BC.ByteString
ownHost d =
  State.readHeld 1 A.parseJSON "/run/idr-mesh/host/instance.json" >>= \case
    State.Held name -> pure (BC.pack (name ++ "." ++ takeBaseName d.peers ++ ".mesh"))
    _ -> fail "Missing Valkey mesh instance name"

founder :: Declaration -> Sentinel -> BC.ByteString -> IO Bool
founder d s host
  | not s.initialPrimary = pure False
  | otherwise = do
      copying <- firstCopyPending d
      raw <- readOptionalFile ("/run/idr-mesh/shared" </> takeBaseName d.peers </> "valkey-founder.json")
      let first = withObject "founder" $ \o -> do
            version <- o .: "version"
            if version == (1 :: Int) then o .: "value" else fail "Unknown mesh value version"
      pure (not copying && (raw >>= A.decodeStrict' >>= parseMaybe first) == Just (BC.unpack (BC.takeWhile (/= '.') host)))

data Endpoint = Endpoint {address :: BC.ByteString, port :: Int}
  deriving (Eq, Ord, Show)

-- A Sentinel's view of the primary: where it is, the configuration epoch
-- of that view, whether it knows of replicas, down ones too, and whether
-- this Sentinel leads a failover. The leader names the old primary until
-- every replica follows the new one.
data Answer = Answer {primary :: Endpoint, epoch :: Integer, replicas :: Bool, failover :: Bool}
  deriving (Eq, Show)

-- The global address of the workload's idr-mesh interface, from
-- /proc/net/if_inet6 of the namespace that the program runs in.
ownAddress :: IO (Maybe IPv6)
ownAddress = do
  content <- try (readFile "/proc/net/if_inet6") :: IO (Either SomeException String)
  pure $ case content of
    Right text -> case [a | l <- lines text, [hex, _, _, "00", _, "idr-mesh"] <- [words l], Just a <- [address hex]] of
      (a : _) -> Just a
      [] -> Nothing
    Left _ -> Nothing
  where
    address hex = case [n | [(n, "")] <- map readHex (chunks hex)] of
      [a, b, c, d] -> Just (toIPv6w (a, b, c, d))
      _ -> Nothing
    chunks [] = []
    chunks s = take 8 s : chunks (drop 8 s)

-- The mesh gives the workload its address a moment after its namespace.
awaitOwnAddress :: IO IPv6
awaitOwnAddress = go (60 :: Int)
  where
    go n =
      ownAddress >>= \case
        Just a -> pure a
        Nothing
          | n > 0 -> threadDelay 1000000 >> go (n - 1)
          | otherwise -> fail "the workload has no mesh address"

-- The service's instances, ready or not, from the mesh's peer file of its own
-- ID, except those that lack the field, as a replaced member lacks its name.
peerFields :: FilePath -> (A.Object -> Parser a) -> IO [a]
peerFields file field = do
  bytes <- readOptionalFile file
  let peers = withObject "peers" $ \o -> do
        version <- o .: "version"
        if version == (1 :: Int) then mapMaybe (parseMaybe (withObject "member" field)) <$> o .: "members" else pure []
  pure $ maybe [] id (bytes >>= A.decodeStrict' >>= parseMaybe peers)

-- What the Sentinel at the target says of the primary `valkey`; nothing
-- where it cannot be reached or monitors none.
askSentinel :: Target -> IO (Maybe Answer)
askSentinel target = do
  result <- try (with 1 target NoLogin (\c -> command 1 c ["SENTINEL", "PRIMARY", "valkey"])) :: IO (Either SomeException Reply)
  pure $ case result of
    Right r@(MultiBulk _) -> do
      let f = fields r
      address <- lookup "ip" f
      port <- lookup "port" f >>= readMaybe . BC.unpack
      epoch <- lookup "config-epoch" f >>= readMaybe . BC.unpack
      known <- lookup "num-slaves" f >>= readMaybe . BC.unpack
      flags <- lookup "flags" f
      pure (Answer (Endpoint address port) epoch (known > (0 :: Integer)) ("failover_in_progress" `BC.isInfixOf` flags))
    _ -> Nothing

-- The other registered members.
otherMembers :: Declaration -> IO [IPv6]
otherMembers d = do
  own <- ownAddress
  nub . filter ((/= own) . Just) . mapMaybe readMaybe <$> peerFields d.peers (.: "address")

-- The answers of every other registered member's Sentinel.
answers :: Declaration -> Sentinel -> IO [Answer]
answers d s = otherMembers d >>= fmap catMaybes . mapM (\a -> askSentinel (Tcp (show a) s.port))

-- The view of the highest epoch, and among its views the most common.
best :: [Answer] -> Maybe Answer
best [] = Nothing
best as = case sortOn (\a -> Down (length (filter ((== a.primary) . (.primary)) highest))) highest of
  (a : _) -> Just a {replicas = any (\b -> b.primary == a.primary && b.replicas) highest}
  [] -> Nothing
  where
    highest = filter ((== maximum (map (.epoch) as)) . (.epoch)) as

classify :: BC.ByteString -> Maybe Answer -> K.Answer
classify _ Nothing = K.NoAnswer
classify own (Just a)
  | a.primary.address == own = K.Me a.replicas
  | otherwise = K.Another

-- Valkey can create an empty append-only file on startup and save an empty
-- snapshot on shutdown, both before the first copy has arrived.
firstCopyPending :: Declaration -> IO Bool
firstCopyPending d
  | Nothing <- d.sentinel = pure False
  | otherwise = isJust <$> optionalFile (getSymbolicLinkStatus (firstCopyPath d))

firstCopyPath :: Declaration -> FilePath
firstCopyPath d = d.paths.state </> "idr-first-copy"

snapshotPath :: Declaration -> FilePath
snapshotPath d = d.paths.state </> d.persistence.dbfilename

-- Whether there is a snapshot with data. Before the first copy is complete,
-- it is one that Valkey received whole and had yet to load. An empty one
-- takes some hundred bytes, so a large one needs no reading.
snapshotHolds :: Declaration -> IO Bool
snapshotHolds d =
  optionalFile (getFileSize (snapshotPath d)) >>= \case
    Nothing -> pure False
    Just size | size > 4096 -> pure True
    Just _ -> do
      (code, output, _) <- readProcessWithExitCode (takeDirectory d.server </> "valkey-check-rdb") [snapshotPath d] ""
      let printed = lines output
          libraries = any (\l -> " functions" `isSuffixOf` l && l /= "[info] 0 functions") printed
      pure (code /= ExitSuccess || "[info] 0 keys read" `notElem` printed || libraries)

dataFound :: Declaration -> IO K.Found
dataFound d = do
  copying <- firstCopyPending d
  rdb <- doesFileExist (snapshotPath d)
  aof <- doesFileExist (d.paths.state </> d.persistence.appenddirname </> (d.persistence.appendfilename <> ".manifest"))
  case (d.persistence.appendonly, rdb, aof) of
    (True, True, False) -> incompatible "appendonly would ignore the existing snapshot. Convert the data before switching."
    (False, _, True) -> incompatible "appendonly is off but an append-only file remains. Migrate it before switching."
    (_, False, False) -> pure K.Empty
    (True, _, _) | copying -> pure K.Empty
    (False, _, _) | copying -> (\holds -> if holds then K.Present else K.Empty) <$> snapshotHolds d
    _ -> pure K.Present
  where
    incompatible reason = logLine reason >> exitWith (ExitFailure 78)
