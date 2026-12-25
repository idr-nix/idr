module Main (main) where

import Control.Applicative ((<|>))
import Control.Concurrent (newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (race_)
import Control.Exception (mask, onException)
import Control.Monad (unless, void)
import Data.Aeson (encode, object, (.=))
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.IP (AddrRange, IPv4, isMatchedTo)
import Data.Maybe (isJust)
import Data.Word (Word16)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), PrivateFile, privateFile, removeIfExists, write)
import IDR.Common.Log (logLine)
import Plum (External (..), Protocol (..), Status (..))
import Plum qualified
import System.Environment (getArgs)
import System.Exit (die)
import System.Posix.Signals (Handler (CatchOnce), installHandler, sigINT, sigTERM)
import Text.Read (readMaybe)
import Uplink (Uplink (..))
import Uplink qualified

-- How to start the next session: with any protocol, or again with the one
-- that holds the mapping. Both ask for the external port used last.
data Plan = Discover (Maybe Word16) | Refresh Protocol Word16

plannedPort :: Plan -> Maybe Word16
plannedPort = \case
  Discover hint -> hint
  Refresh _ port -> Just port

-- Only PCP tells its clients that the external address changed. With the
-- other protocols, libplum asks for the address again only in a new session.
refreshSeconds :: Double
refreshSeconds = 120

-- The time a new session gets to confirm the mapping it refreshes.
confirmSeconds :: Double
confirmSeconds = 20

-- A router behind another NAT maps to an address that nobody can reach.
reachable :: IPv4 -> Bool
reachable address = not (any (address `isMatchedTo`) reserved)
  where
    reserved =
      [ "0.0.0.0/8",
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.0.0.0/24",
        "192.0.2.0/24",
        "192.168.0.0/16",
        "198.18.0.0/15",
        "198.51.100.0/24",
        "203.0.113.0/24",
        "224.0.0.0/3"
      ] ::
        [AddrRange IPv4]

type Publish = Maybe External -> IO ()

publisher :: PrivateFile -> FilePath -> IO Publish
publisher file path = do
  removeIfExists path
  published <- newIORef Nothing
  pure $ \next -> do
    previous <- readIORef published
    unless (next == previous) $ do
      case next of
        Nothing -> removeIfExists path >> logLine "No usable mapping"
        Just external -> do
          write Atomic (Just 0o644) file . BL.toStrict . encode $
            object ["version" .= (1 :: Int), "address" .= show external.address, "port" .= external.port]
          logLine ("Mapped " ++ show external.address ++ ":" ++ show external.port)
      writeIORef published next

run :: Word16 -> Publish -> Plan -> IO ()
run internal publish plan =
  Uplink.current >>= \case
    Nothing -> publish Nothing >> pause 5 >> run internal publish plan
    Just uplink -> session internal publish uplink plan >>= run internal publish

session :: Word16 -> Publish -> Uplink -> Plan -> IO Plan
session internal publish uplink plan = mask $ \restore -> do
  mapping <- Plum.start uplink.gateway protocol internal (plannedPort plan)
  let end = publish Nothing >> Plum.release mapping
  next <- restore (follow publish uplink plan mapping) `onException` end
  case next of
    Refresh _ _ -> Plum.leave mapping
    Discover _ -> end
  pure next
  where
    protocol = case plan of
      Discover _ -> Nothing
      Refresh known _ -> Just known

-- Watches a session until another one has to replace it. libplum reports no
-- event when it loses a mapping, so ask it for the state.
follow :: Publish -> Uplink -> Plan -> Plum.Mapping -> IO Plan
follow publish uplink plan mapping = do
  started <- getMonotonicTime
  let go interrupted held = do
        age <- subtract started <$> getMonotonicTime
        now <- Uplink.current
        status <- Plum.query mapping
        let rediscover = Discover (held <|> plannedPort plan)
        case (now, status) of
          -- Keep the session: only it can delete the mapping once the same
          -- uplink is back.
          (Nothing, _) -> publish Nothing >> pause 1 >> go True held
          (Just found, _) | interrupted || not (Uplink.same uplink found) -> pure rediscover
          (_, Ended) -> publish Nothing >> pause 5 >> pure rediscover
          (_, Mapped protocol external) -> do
            publish (if reachable external.address then Just external else Nothing)
            if protocol /= Pcp && age > refreshSeconds
              then pure (Refresh protocol external.port)
              else pause 5 >> go False (Just external.port)
          (_, Unmapped) -> case plan of
            Refresh _ _
              | isJust held || age > confirmSeconds -> pure rediscover
              | otherwise -> pause 1 >> go False held
            Discover _ -> do
              publish Nothing
              pause (if age < 60 then 1 else 5)
              go False held
  go False Nothing

pause :: Int -> IO ()
pause seconds = threadDelay (seconds * 1000000)

main :: IO ()
main =
  getArgs >>= \case
    [number, path] | Just internal <- readPort number -> do
      publish <- (`publisher` path) =<< privateFile path
      stopping <- newEmptyMVar
      mapM_ (\signal -> void (installHandler signal (CatchOnce (putMVar stopping ())) Nothing)) [sigTERM, sigINT]
      race_ (takeMVar stopping) (run internal publish (Discover Nothing))
    _ -> die "usage: idr-portmap INTERNAL_UDP_PORT MAPPING_FILE"
  where
    readPort text = do
      number <- readMaybe text :: Maybe Int
      if number >= 1 && number <= 65535 then Just (fromIntegral number) else Nothing
