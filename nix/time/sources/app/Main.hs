module Main (main) where

import Control.Concurrent (newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), withObject, (.:))
import Data.ByteString.Char8 qualified as B
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, toLower)
import Data.IP (IP, IPv6)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Common.File qualified as File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (ChildStderr (..), readProcessBytes)
import IDR.Common.State (Held (..), readHeld, readJson)
import MAlonzo.Code.Fallback (allow, since)
import System.Directory (doesDirectoryExist)
import System.Environment (getArgs)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.INotify (EventVariety (Delete, MoveIn, MoveOut), addWatch, withINotify)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Settings = Settings
  { version :: Int,
    runtime :: FilePath,
    chronyc :: FilePath,
    collecting :: Bool,
    uplink :: Bool,
    fallbackDelaySeconds :: Maybe Integer,
    hostClock :: Bool,
    meshServers :: Map String Gateway,
    names :: [String]
  }
  deriving (Generic, FromJSON)

data Gateway = Gateway {port :: Int} deriving (Generic, FromJSON)

newtype Peer = Peer [String]

instance FromJSON Peer where
  parseJSON = withObject "mesh peer" $ \o -> do
    v <- o .: "version"
    unless (v == (1 :: Int)) $ fail "unsupported peer file version"
    instances <- o .: "instances"
    Peer <$> mapM (.: "address") instances

peers, uplinks :: FilePath
peers = "/run/idr-mesh/peers"
uplinks = "/run/idr-ntp-uplink"

data Sources = Sources
  { ready :: Map String Int,
    learned :: Set String
  }
  deriving (Eq)

-- A name from a lease must occupy exactly one server argument. Leave DNS
-- resolution and address changes to Chrony in the service's namespace.
sourceName :: String -> Maybe String
sourceName raw
  | Just ip <- readMaybe @IP raw = Just (show ip)
  | T.length name <= 253 && all label (T.splitOn "." name) = Just (map toLower (T.unpack name))
  | otherwise = Nothing
  where
    text = T.pack raw
    name = fromMaybe text (T.stripSuffix "." text)
    label l = not (T.null l) && T.length l <= 63 && T.head l /= '-' && T.last l /= '-' && T.all allowed l
    allowed c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-'

discover :: Settings -> IO Sources
discover s = do
  mesh <- forM (Map.toList s.meshServers) $ \(peer, gateway) -> do
    Peer addresses <- readJson (peers </> peer ++ ".json")
    forM addresses $ \address -> case readMaybe address :: Maybe IPv6 of
      Nothing -> fail "invalid mesh address"
      Just ip -> pure (show ip, gateway.port)
  servers <-
    if not s.uplink
      then pure []
      else do
        snapshot <- readHeld 1 parseJSON (uplinks </> "servers.json")
        case snapshot of
          Held addresses -> pure addresses
          Absent -> pure []
          Unusable why -> fail ("invalid uplink snapshot: " ++ why)
  let ready = Map.fromList (concat mesh)
      configured = Set.fromList (mapMaybe sourceName s.names)
      learned = Set.fromList (mapMaybe sourceName servers)
  pure $ Sources ready (learned Set.\\ (configured <> Map.keysSet ready))

render :: Sources -> B.ByteString
render src =
  B.pack . unlines $
    ["server " ++ ip ++ " port " ++ show p ++ " iburst minpoll 3 maxpoll 5 maxunreach 0 prefer trust" | (ip, p) <- Map.toList src.ready]
      ++ ["server " ++ host ++ " iburst maxunreach 0" | host <- Set.toList src.learned]

command :: Settings -> [String] -> IO B.ByteString
command s args = do
  result <-
    timeout 5000000 $
      readProcessBytes
        InheritStderr
        s.chronyc
        (["-c", "-N", "-h", s.runtime </> "control", "-m"] ++ args)
  case result of
    Nothing -> fail "chronyc timed out"
    Just (ExitFailure _, out) -> fail ("chronyc: " ++ B.unpack out)
    Just (ExitSuccess, out) -> pure out

type Reports = Map String Char

-- With -N, even a server still awaiting DNS is reported by the name with
-- which it was configured. Include unresolved sources (-a) in the inventory.
observe :: Settings -> IO (Reports, Double)
observe s = do
  rows <- B.lines <$> command s (["tracking" | s.collecting] ++ ["selectdata -a"])
  (offset, sources) <- if s.collecting then tracking rows else pure (0, rows)
  reports <- forM sources $ \row -> case B.split ',' row of
    state : name : _
      | B.length state == 1 && name /= "?" ->
          pure (B.unpack name, B.head state)
    _ -> fail "incomplete chronyc selectdata report"
  pure (Map.fromList reports, offset)
  where
    -- After a source is removed, -N can no longer look up the name of
    -- the last reference. The tracking row still follows the diagnostic.
    tracking ("503 No such source" : rows) = tracking rows
    tracking (row : rows)
      | _ : _ : _ : _ : field : _ <- B.split ',' row,
        Just n <- readMaybe (B.unpack field) =
          pure (n, rows)
    tracking _ = fail "invalid chronyc tracking report"

-- Ignore monitoring-only sources ('N') and sources rejected for lack of
-- samples, staleness, synchronisation, stratum, distance or jitter. A tie
-- ('x') must not give the uplink a deciding vote.
choose :: Settings -> Integer -> Maybe Integer -> Reports -> Sources -> Integer -> (Maybe Integer, Sources)
choose s now prior reports src delay
  | allow now (delay * 1000000000) outage = (outage, src)
  | otherwise = (outage, src {learned = Set.empty})
  where
    -- The optional reference clock has no row if the VM lacks its device.
    expected = s.names ++ Map.keys src.ready ++ ["PHC0" | s.hostClock && Map.member "PHC0" reports]
    unavailable state = elem state ("NMSsrd~" :: String)
    outage = since now prior [unavailable <$> Map.lookup name reports | name <- expected]

publish :: Settings -> Sources -> (Reports, Double) -> Int -> Int -> [Double] -> IO ()
publish s src (reports, offset) rounds reloads phases = do
  usage <- getProcessTimes
  ticks <- getSysVar ClockTick
  let cpu = sum [realToFrac (f usage) | f <- [userTime, systemTime, childUserTime, childSystemTime]] / fromIntegral ticks :: Double
      selected = Map.keysSet (Map.filter (== '*') reports)
      metric name value = "idr_time_" ++ name ++ " " ++ value
      choice name keys = metric ("selected{tier=\"" ++ name ++ "\"}") (if Set.disjoint selected keys then "0" else "1")
      metrics =
        [ metric "synchronised" (if Set.null selected then "0" else "1"),
          metric "sources" (show (Map.size reports)),
          metric "reconciliations_total" (show rounds),
          metric "source_reloads_total" (show reloads),
          metric "offset_seconds" (show offset),
          metric "reconcile_seconds" (show (sum phases)),
          metric "controller_cpu_seconds_total" (show cpu),
          choice "mesh" (Map.keysSet src.ready),
          choice "configured" (Set.fromList s.names),
          choice "uplink" src.learned,
          choice "host" (Set.singleton "PHC0")
        ]
          ++ zipWith (\stage t -> metric ("phase_seconds{phase=\"" ++ stage ++ "\"}") (show t)) ["discover", "observe", "apply"] phases
  write (s.runtime </> "time.prom") $ B.pack (unlines metrics)

write :: FilePath -> B.ByteString -> IO ()
write path bytes = do
  file <- File.privateFile path
  File.write File.Atomic (Just 0o600) file bytes

main :: IO ()
main = do
  [path] <- getArgs
  s <- readJson path :: IO Settings
  unless (s.version == 1) $ fail "unsupported time configuration version"
  let directories = [peers | not (Map.null s.meshServers)] ++ [uplinks | s.uplink]
      file = s.runtime </> "dynamic.sources"
  withINotify $ \notify -> do
    changed <- newEmptyMVar
    forM_ directories $ \directory -> do
      exists <- doesDirectoryExist directory
      when exists $ void $ addWatch notify [MoveIn, MoveOut, Delete] (B.pack directory) $ \_ -> void (tryPutMVar changed ())
    let loop previous prior rounds reloads = do
          began <- getMonotonicTime
          result <- trySync $ do
            src <- discover s
            readAt <- getMonotonicTime
            let fallback = if Set.null src.learned then Nothing else s.fallbackDelaySeconds
            sample <- if isJust fallback then observe s else pure (Map.empty, 0)
            observed <- getMonotonicTime
            let (outage, desired) = maybe (Nothing, src) (choose s (floor (observed * 1e9)) prior (fst sample) src) fallback
                update = Just desired /= previous
                count = if update then reloads + 1 else reloads
            when update $ do
              write file (render desired)
              void $ command s ["reload sources"]
            when s.collecting $ do
              end <- getMonotonicTime
              status <- trySync $ do
                report <- if isJust fallback then pure sample else observe s
                publish s desired report rounds count [readAt - began, observed - readAt, end - observed]
              either (logLine . describe) pure status
            pure (Just desired, outage, count, if isJust fallback then 10 else 30)
          (next, outage, count, delay) <- case result of
            Left failure -> do
              logLine (describe failure)
              pure (Nothing, Nothing, reloads, 5)
            Right active -> pure active
          event <- timeout (delay * 1000000) (takeMVar changed)
          forM_ event $ \() -> threadDelay 200000
          loop next outage (rounds + 1) count
    loop Nothing Nothing 1 0
