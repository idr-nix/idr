{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Another program chooses a path to each remote machine and publishes it.
-- WireGuard reaches the machine at one stable address per IP family, while
-- the packets go to the physical address behind it. Follow the selected
-- family and make room for the extra headers.
module IDR.Network.Connectivity
  ( Selection (..),
    Selections,
    Published (..),
    rebase,
    Source,
    newSource,
    refresh,
    latest,
    forget,
    Progress (..),
    progress,
    acknowledge,
    watch,
  )
where

import Control.Concurrent.MVar (newMVar, takeMVar, tryPutMVar)
import Control.Exception (bracket)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Either (partitionEithers)
import Data.IORef
import Data.IP (AddrRange, IP (..), IPv6, addr, fromIPv6b, isMatchedTo, mlen, toIPv6b)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Word (Word16)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (trySync)
import IDR.Common.State (decodeJson)
import IDR.Network.Kernel (runtime)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.INotify
import Text.Read (readMaybe)

pathsFile, acknowledgement :: FilePath
pathsFile = "/run/idr-connectivity/paths.json"
acknowledgement = runtime </> "connectivity.json"

data Selection = Selection
  { selected :: IP,
    physical :: IP,
    -- With nothing, packets keep the port of the WireGuard endpoint.
    port :: Maybe Word16,
    -- Bytes between the UDP header and the WireGuard packet.
    overhead :: Int,
    maxPathMTU :: Int
  }
  deriving (Eq)

-- By both stable addresses of the remote machine.
type Selections = Map IP Selection

type PrefixMove = (AddrRange IPv6, AddrRange IPv6)

data Published = Published {generation :: String, selections :: Selections, retiring :: Selections, prefixes :: [PrefixMove]}

-- A peer can have been idle so long that only WireGuard knows its
-- address. Preserve the leading bytes after the old network prefix.
rebase :: [PrefixMove] -> IP -> IP
rebase [] ip = ip
rebase changes original@(IPv6 ip)
  | Just (old, new) <- find (isMatchedTo ip . fst) changes =
      let prefix = take (mlen new `div` 8) (fromIPv6b (addr new))
          suffix = drop (mlen old `div` 8) (fromIPv6b ip)
       in IPv6 (toIPv6b (take 16 (prefix ++ suffix)))
  | otherwise = original
rebase _ ip = ip

instance FromJSON Published where
  parseJSON = withObject "connectivity paths" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) (fail "Unsupported version of the connectivity paths")
    generation <- o .: "generation"
    when (null generation) (fail "Missing generation of the connectivity paths")
    listed <- o .: "paths" :: Parser [Value]
    entries <- concat <$> mapM path listed
    let active = M.fromList entries
    changes <- o .:? "renumber" .!= [] >>= mapM (move active)
    let (renumber, prefixes) = partitionEithers changes
        retiring = M.fromList renumber
        selections = M.union active retiring
    unless (M.size selections == length entries + length renumber) (fail "Several paths share a stable address")
    pure (Published generation selections retiring prefixes)
    where
      move _ (old, new) | '/' `elem` old = case (readMaybe old, readMaybe new) of
        (Just source, Just target)
          | let aligned p = mlen p `mod` 8 == 0 && mlen p >= 8 && mlen p <= 64,
            aligned source && aligned target && mlen source <= mlen target,
            not (addr target `isMatchedTo` source) ->
              pure (Right (source, target))
        _ -> fail "Expected distinct byte-aligned IPv6 prefixes with enough bits for the new address"
      -- Before returning the old IPv4 prefix to the uplink, move even
      -- idle peers off it. The stable IPv6 address stays on the tunnel
      -- while a shared path waits for a fresh proof.
      move known (old, stable) = do
        v4 <- address old
        v6 <- address stable
        case (v4, v6) of
          (IPv4 _, IPv6 _) -> pure (Left (v4, M.findWithDefault (Selection v6 v6 Nothing 0 1500) v6 known))
          _ -> fail "Expected an old IPv4 alias and a stable IPv6 alias"
      path = withObject "connectivity path" $ \o -> do
        v4 <- o .: "ipv4" >>= address
        v6 <- o .: "ipv6" >>= address
        choice <- Selection <$> (o .: "selected" >>= address) <*> (o .: "physical" >>= address) <*> o .:? "port" <*> o .: "overhead" <*> o .: "maxPathMTU"
        case (v4, v6) of
          (IPv4 _, IPv6 _) -> pure ()
          _ -> fail ("Expected an IPv4 and an IPv6 address: " ++ show (v4, v6))
        unless (choice.selected `elem` [v4, v6]) (fail ("Selected address is neither " ++ show v4 ++ " nor " ++ show v6))
        unless (choice.port /= Just 0 && choice.overhead >= 0 && choice.overhead <= 1000 && choice.maxPathMTU >= 1280 && choice.maxPathMTU <= 65535) $
          fail ("Invalid path to " ++ show v4)
        pure [(v4, choice), (v6, choice)]
      address :: String -> Parser IP
      address text = maybe (fail ("Invalid IP address " ++ show text)) pure (readMaybe text)

-- The last valid file, with its bytes so that a pass can tell whether it
-- changed, and the generation last acknowledged.
data Source = Source
  { contents :: IORef (Maybe (BS.ByteString, Published)),
    acknowledged :: IORef (Maybe String)
  }

newSource :: IO Source
newSource = Source <$> newIORef Nothing <*> newIORef Nothing

-- A missing or invalid file proves nothing about the paths in use. Hold on to
-- the last valid one until its publisher replaces it. Only a file that is
-- there can be acknowledged.
refresh :: Source -> IO Bool
refresh source =
  File.readOptionalFile pathsFile >>= \case
    Nothing -> False <$ withdraw source
    Just bytes -> do
      previous <- readIORef source.contents
      unless (fmap fst previous == Just bytes) $ do
        published <- decodeJson pathsFile bytes
        writeIORef source.contents (Just (bytes, published))
      pure True

latest :: Source -> IO (Maybe Published)
latest source = fmap snd <$> readIORef source.contents

withdraw :: Source -> IO ()
withdraw source = do
  writeIORef source.acknowledged Nothing
  File.removeIfExists acknowledgement

forget :: Source -> IO ()
forget source = writeIORef source.contents Nothing >> withdraw source

data Progress = Progress {published :: Maybe String, applied :: Maybe String, pending :: Bool}
  deriving (Eq, Generic, FromJSON, ToJSON)

progress :: Source -> Bool -> IO Progress
progress source settled = do
  published <- fmap (\(_, p) -> p.generation) <$> readIORef source.contents
  applied <- readIORef source.acknowledged
  pure (Progress published applied (not settled))

-- The publisher waits for this before it activates a path with less room.
acknowledge :: Source -> IO ()
acknowledge source = do
  published <- fmap (\(_, p) -> p.generation) <$> readIORef source.contents
  applied <- readIORef source.acknowledged
  forM_ published $ \generation -> unless (applied == published) $ do
    target <- File.privateFile acknowledgement
    File.write File.Atomic (Just 0o644) target (BL.toStrict (encode (object ["version" .= (1 :: Int), "generation" .= generation])) <> "\n")
    writeIORef source.acknowledged published

-- The directory can appear after this daemon starts and return as another
-- one. Periodic scans cover an event missed in between.
watch :: IO () -> IO ()
watch wake = bracket initINotify killINotify $ \inotify -> do
  let directory = takeDirectory pathsFile
      isDirectory event = case event of
        Created {filePath} -> filePath == B.pack (takeFileName directory)
        MovedIn {filePath} -> filePath == B.pack (takeFileName directory)
        _ -> False
  replaced <- newMVar ()
  let again = void (tryPutMVar replaced ())
      notify event = case event of
        Ignored -> again
        _ -> wake
  _ <- addWatch inotify [Create, MoveIn] (B.pack (takeDirectory directory)) (\event -> when (isDirectory event) again)
  forever $ do
    takeMVar replaced
    -- Watching the same directory twice only updates the first watch.
    void (trySync (addWatch inotify [MoveIn, CloseWrite, Delete] (B.pack directory) notify))
    wake
