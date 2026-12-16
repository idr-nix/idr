{-# LANGUAGE OverloadedStrings #-}

module IDR.Mesh.UnitState (UnitState (..), ServiceState (..), shuttingDown, unitRunning, unitState, unitStates, serviceStates, stopTiming, tryRestart, withUnitQueries) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.STM
import Control.Exception (bracket)
import Control.Monad (forM_, forever)
import DBus
import DBus.Client (Client, call_, connect, disconnect, getPropertyValue)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, ord)
import Data.Either (rights)
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import IDR.Common.Process (ChildStderr (CloseStderr), readProcessBytes)
import IDR.Mesh.Common (trySync)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Text.Printf (printf)
import Text.Read (readMaybe)
import UnliftIO.Async (pooledForConcurrentlyN)

-- A single systemd observation. Match the invocation before accepting any
-- readiness report, since a process can restart under the same unit name.
data UnitState = UnitState {unitActive :: Text, unitSub :: Text, unitJob :: Word32, unitJobType :: Text, unitInvocation :: Maybe Text, unitIdle :: Bool, unitNetworkReady :: Bool}

data ServiceState = ServiceState {serviceRestarts :: Int, serviceReload :: Text}

unitRunning :: UnitState -> Bool
unitRunning unit = unitActive unit `elem` ["active", "reloading", "refreshing"]

shuttingDown :: IO Bool
shuttingDown = (== ["stopping"]) . BC.words . snd <$> readProcessBytes CloseStderr "systemctl" ["is-system-running"]

unitState :: String -> IO (Maybe UnitState)
unitState name = Map.lookup name <$> unitStates [name]

-- Each request gets an observation made after it was submitted. Requests
-- arriving during a query wait for the next batch, even for the same unit.
withUnitQueries :: ((String -> IO (Maybe UnitState)) -> IO a) -> IO a
withUnitQueries use = do
  queue <- newTQueueIO
  let query name = do
        reply <- newEmptyTMVarIO
        atomically (writeTQueue queue (name, reply))
        atomically (takeTMVar reply)
      serve = forever $ do
        first <- atomically (readTQueue queue)
        threadDelay 50000
        requests <- (first :) <$> atomically (flushTQueue queue)
        states <- unitStates (map fst requests)
        atomically $ forM_ requests $ \(name, reply) ->
          putTMVar reply (Map.lookup name states)
  either id id <$> race serve (use query)

-- systemd lists the states of many units at once, but without their
-- invocations. An invocation that is the same before and after the list
-- belongs to the state in it. `systemctl show` would have systemd compute
-- every property of each unit, which takes it milliseconds.
unitStates :: [String] -> IO (Map String UnitState)
unitStates names = querySystemd Map.empty (settle (5 :: Int) (Set.toList (Set.fromList names)))
  where
    settle _ [] _ = pure Map.empty
    settle 0 _ _ = pure Map.empty
    settle tries wanted systemd = do
      before <- invocations systemd wanted
      listed <- list systemd wanted
      after <- invocations systemd wanted
      let moved = [name | name <- wanted, Map.lookup name before /= Map.lookup name after]
      states <- Map.traverseWithKey observe (Map.intersectionWith (,) listed (Map.withoutKeys after (Set.fromList moved)))
      Map.union states <$> settle (tries - 1) moved systemd
    observe name ((active, sub, job, kind), invocation) = do
      -- A oneshot that only provides a network has no process to fail
      -- when a required resource goes away.
      ready <- if sub == "exited" then doesFileExist ("/run/idr-network/ready" </> name) else pure True
      pure (UnitState active sub job kind invocation (active `elem` ["inactive", "failed"] && job == 0) ready)

-- How often systemd restarted each service, and how its last reload ended.
serviceStates :: [String] -> IO (Map String ServiceState)
serviceStates names = querySystemd Map.empty $ \systemd ->
  each names $ \name -> do
    restarts <- property systemd name "org.freedesktop.systemd1.Service" "NRestarts" :: IO Word32
    ServiceState (fromIntegral restarts) <$> property systemd name "org.freedesktop.systemd1.Service" "ReloadResult"

-- For a service stopped directly by signal, systemd leaves active when
-- sending the signal. Its timestamp uses monotonic microseconds. An invocation
-- that never became active still has the timestamp of an earlier one, and gets
-- its signal at its latest change of state.
stopTiming :: String -> Text -> IO (Maybe (Word32, Word64))
stopTiming name expected = querySystemd Nothing $ \systemd -> do
  before <- invocationOf systemd name
  if before /= Just expected
    then pure Nothing
    else do
      let time = property systemd name "org.freedesktop.systemd1.Unit"
      pid <- property systemd name "org.freedesktop.systemd1.Service" "MainPID"
      started <- time "InactiveExitTimestampMonotonic"
      left <- time "ActiveExitTimestampMonotonic"
      exitTime <- if left > started then pure left else time "StateChangeTimestampMonotonic"
      after <- invocationOf systemd name
      pure (if after == before then Just (pid, exitTime) else Nothing)

-- Refuse to displace a queued stop. The job belongs to systemd after
-- submission even when the caller stops waiting during shutdown.
tryRestart :: String -> IO Word32
tryRestart name = withSystemd $ \systemd -> do
  reply <- call_ systemd (methodCall "/org/freedesktop/systemd1" "org.freedesktop.systemd1.Manager" "TryRestartUnit") {methodCallDestination = Just service, methodCallBody = [toVariant (name ++ ".service"), toVariant ("fail" :: Text)]}
  case methodReturnBody reply of
    [v] | Just path <- fromVariant v, Just job <- stripPrefix "/org/freedesktop/systemd1/job/" (formatObjectPath path) >>= readMaybe -> pure job
    _ -> fail ("Unexpected reply to TryRestartUnit for " ++ name)

-- Missing observations must not masquerade as an inactive unit.
querySystemd :: a -> (Client -> IO a) -> IO a
querySystemd unknown use = either (const unknown) id <$> trySync (withSystemd use)

withSystemd :: (Client -> IO a) -> IO a
withSystemd use = do
  result <- timeout 25000000 (bracket open disconnect use)
  maybe (fail "Systemd D-Bus request timed out") pure result
  where
    open = maybe (fail "Invalid D-Bus address") connect (address "unix" (Map.singleton "path" "/run/dbus/system_bus_socket"))

invocations :: Client -> [String] -> IO (Map String (Maybe Text))
invocations systemd names = each names (invocationOf systemd)

invocationOf :: Client -> String -> IO (Maybe Text)
invocationOf systemd name = do
  ident <- property systemd name "org.freedesktop.systemd1.Unit" "InvocationID"
  pure (if BS.length ident == 16 then Just (T.pack (concatMap (printf "%02x") (BS.unpack ident))) else Nothing)

list :: Client -> [String] -> IO (Map String (Text, Text, Word32, Text))
list systemd names = do
  reply <- call_ systemd (methodCall "/org/freedesktop/systemd1" "org.freedesktop.systemd1.Manager" "ListUnitsByNames") {methodCallDestination = Just service, methodCallBody = [toVariant (map (++ ".service") names)]}
  units <- maybe (fail "Unexpected reply to ListUnitsByNames") pure (traverse fromVariant (methodReturnBody reply)) :: IO [[Listed]]
  pure (Map.fromList [(T.unpack name, (active, sub, job, kind)) | (unit, _, _, active, sub, _, _, job, kind, _) <- concat units, Just name <- [T.stripSuffix ".service" unit]])

type Listed = (Text, Text, Text, Text, Text, Text, ObjectPath, Word32, Text, ObjectPath)

-- An unloaded unit can disappear between property reads. Leave its
-- observation out of the batch without losing the other units' results.
each :: [String] -> (String -> IO a) -> IO (Map String a)
each names act = Map.fromList . rights <$> pooledForConcurrentlyN 32 names (\name -> trySync ((name,) <$> act name))

property :: (IsValue a) => Client -> String -> InterfaceName -> MemberName -> IO a
property systemd name interface member =
  getPropertyValue systemd (methodCall (unitPath name) interface member) {methodCallDestination = Just service}
    >>= either (fail . show) pure

service :: BusName
service = "org.freedesktop.systemd1"

unitPath :: String -> ObjectPath
unitPath name = objectPath_ ("/org/freedesktop/systemd1/unit/" ++ concat (zipWith escape [0 :: Int ..] (name ++ ".service")))
  where
    escape i c
      | isAsciiUpper c || isAsciiLower c || (isDigit c && i > 0) = [c]
      | otherwise = printf "_%02x" (ord c)
