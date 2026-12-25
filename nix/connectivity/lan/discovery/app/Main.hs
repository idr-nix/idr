module Main (main) where

import Control.Concurrent (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (mapConcurrently_, race)
import Control.Concurrent.STM (atomically, newTVarIO, readTVarIO, writeTVar)
import Control.Exception (onException)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson (FromJSON (..), encode, object, withObject, (.:), (.=))
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.IP (IP)
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (maybeToList)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (trySync)
import IDR.Common.State (decodeJson, readJson)
import IDR.LAN.Advertise (advertise, answerQuery, newAdvertiser)
import IDR.LAN.Identity (Public, parseIdentity, parsePublic, publicOf, publicText)
import IDR.LAN.Interfaces (Selection, follow)
import IDR.LAN.Lookup (Published, find, newFinder, receiveOffers)
import IDR.LAN.Metrics (count, export, newCounters, timed)
import IDR.LAN.Multicast (maintain)
import IDR.LAN.Names (serve)
import Network.Socket (Socket, mkSocket, setNonBlockIfNeeded)
import System.Directory (doesFileExist)
import System.Environment (getArgs, getEnv, lookupEnv)
import System.FilePath ((</>))
import System.Posix.Files (getFileStatus, modificationTimeHiRes)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (Handler (Catch), installHandler, sigTERM, sigUSR2)
import Text.Read (readMaybe)

data Settings = Settings
  { version :: Int,
    -- The advertised public key, or nothing to advertise none.
    publicKey :: Maybe String,
    port :: Int,
    uplinks :: Selection,
    peers :: [String],
    metrics :: Maybe FilePath
  }
  deriving (Generic, FromJSON)

newtype Report = Report Published

instance FromJSON Report where
  parseJSON = withObject "peers" $ \o -> do
    v <- o .: "version"
    unless (v == (1 :: Int)) $ fail "unsupported version"
    found <- o .: "peers"
    Report <$> traverse (traverse (maybe (fail "invalid address") pure . readMaybe @IP)) found

report :: FilePath
report = "/run/idr-connectivity-lan/peers.json"

-- A stop withdraws the addresses. A restart, which systemd requests with
-- another signal, leaves them to the next run.
data End = Stop | Restart

main :: IO ()
main = do
  [path] <- getArgs
  settings <- readJson path :: IO Settings
  unless (settings.version == 1) $ fail "unsupported configuration version"
  ending <- newEmptyMVar
  forM_ [(sigTERM, Stop), (sigUSR2, Restart)] $ \(signal, end) ->
    installHandler signal (Catch (putMVar ending end)) Nothing
  let withdraw = write (Map.fromList [(label, []) | label <- settings.peers])
  -- The next run may fail as well, and nothing would let the addresses expire.
  ended <- race (takeMVar ending) (run settings) `onException` withdraw
  case ended of
    Left Restart -> File.touch report
    _ -> withdraw

write :: Published -> IO ()
write found = do
  file <- File.privateFile report
  File.write File.Atomic (Just 0o644) file . BL.toStrict $
    encode (object ["version" .= (1 :: Int), "peers" .= Map.map (map show) found]) <> "\n"

-- What a previous run left just now. After a crash or a longer gap nothing
-- tells how old the proofs are.
inherit :: IO Published
inherit = do
  present <- doesFileExist report
  if not present
    then pure Map.empty
    else do
      now <- getPOSIXTime
      status <- getFileStatus report
      let age = now - modificationTimeHiRes status
      previous <- if age >= 0 && age < 15 then trySync (B.readFile report >>= decodeJson report) else pure (Right (Report Map.empty))
      pure (either (const Map.empty) (\(Report found) -> found) previous)

run :: Settings -> IO ()
run settings = do
  credentials <- if null settings.peers && settings.publicKey == Nothing then pure "" else getEnv "CREDENTIALS_DIRECTORY"
  let load parse name = do
        bytes <- File.readRegularFile (credentials </> name)
        either (\problem -> fail (name ++ ": " ++ problem)) pure (parse bytes)
      -- The retained value equals the current one outside a rotation.
      both parse suffix = mapM (load parse . (++ suffix)) ["current", "previous"]
  identities <- maybe (pure []) (const (both parseIdentity "-identity")) settings.publicKey
  forM_ (zip (maybeToList settings.publicKey) (take 1 identities)) $ \(declared, identity) ->
    unless (publicText (publicOf identity) == B.pack declared) $
      fail "The discovery key and idr.connectivity.lan.publicKey do not belong together"
  trusted <- fmap Map.fromList . forM settings.peers $ \label ->
    (\publics -> (label, nub publics :: [Public])) <$> both parsePublic ("-peer-" ++ label)
  names <- resolverSocket

  counters <- newCounters
  interfaces <- newTVarIO Map.empty
  links <- newTVarIO Map.empty
  previous <- inherit
  published <- newTVarIO (Map.union (Map.intersection previous trusted) (Map.map (const []) trusted))
  let distinct = Map.elems (Map.fromList [(publicOf i, i) | i <- identities])
      advertising = not (null distinct)
      finding = not (Map.null trusted)
  advertiser <- newAdvertiser distinct (fromIntegral settings.port) links counters
  finder <- newFinder trusted links counters
  let receive index from bytes = do
        when advertising (answerQuery advertiser index from bytes)
        when finding (receiveOffers finder index from bytes)
      publish found = do
        write found
        atomically (writeTVar published found)
      gauges = do
        found <- readTVarIO published
        current <- readTVarIO links
        pure (("uplinks", fromIntegral (Map.size current)) : [("addresses{peer=\"" ++ label ++ "\"}", fromIntegral (length ips)) | (label, ips) <- Map.toList found])
      refresh observed = do
        count counters "refreshes_total"
        atomically (writeTVar interfaces observed)
  mapConcurrently_ id $
    [ follow settings.uplinks (timed counters "refresh_seconds_total") refresh,
      maintain interfaces links receive
    ]
      ++ [advertise advertiser | advertising]
      ++ [if finding then find finder previous publish else publish Map.empty]
      ++ [serve published s | s <- maybeToList names]
      ++ [export counters path gauges | path <- maybeToList settings.metrics]

-- The socket of idr-connectivity-lan.socket, where the machine resolves names.
resolverSocket :: IO (Maybe Socket)
resolverSocket = do
  self <- getProcessID
  owner <- lookupEnv "LISTEN_PID"
  passed <- lookupEnv "LISTEN_FDS"
  if (owner >>= readMaybe) == Just self && passed == Just "1"
    then setNonBlockIfNeeded 3 >> Just <$> mkSocket 3
    else pure Nothing
