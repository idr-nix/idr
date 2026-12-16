{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Holds a delay lock of logind's shutdown, so that the machine stops only
-- after the drain. Logind waits for it up to InhibitDelayMaxSec, and keeps it
-- across its own restarts.
module Shutdown (hold) where

import Control.Concurrent.STM (atomically, newTQueueIO, readTQueue, writeTQueue)
import Control.Exception (bracket, displayException)
import Control.Monad (when)
import DBus
import DBus.Client
import DBus.Socket (authenticatorWithUnixFds, defaultSocketOptions, socketAuthenticator)
import IDR.Common.Log (logLine, trySync)
import System.Posix.IO (closeFd)
import System.Posix.Types (Fd)

login1 :: ObjectPath
login1 = "/org/freedesktop/login1"

manager :: InterfaceName
manager = "org.freedesktop.login1.Manager"

logind :: BusName
logind = "org.freedesktop.login1"

-- Runs the drain when logind announces a shutdown, and the return when it
-- cancels one that it had announced.
hold :: IO () -> IO () -> IO ()
hold drain resume = do
  systemBus <- getSystemAddress >>= maybe (fail "No system bus address") pure
  let options = defaultClientOptions {clientSocketOptions = defaultSocketOptions {socketAuthenticator = authenticatorWithUnixFds}}
  bracket (connectWith options systemBus) disconnect $ \bus -> do
    events <- newTQueueIO
    _ <- addMatch bus matchAny {matchPath = Just login1, matchInterface = Just manager, matchMember = Just "PrepareForShutdown"} $ \s ->
      case signalBody s of
        [v] | Just started <- fromVariant v -> atomically (writeTQueue events (signalSender s, started))
        _ -> pure ()
    lock <- inhibit bus
    -- A shutdown that began before the subscription went unannounced.
    preparing <- getPropertyValue bus (methodCall login1 manager "PreparingForShutdown") {methodCallDestination = Just logind}
    owner <- nameOwner bus
    when (either (const False) id preparing) (atomically (writeTQueue events (Just owner, True)))
    -- Any client can send the signal. Only logind's counts.
    let next = do
          (sender, started) <- atomically (readTQueue events)
          current <- nameOwner bus
          if sender == Just current then pure started else next
        holding fd =
          next >>= \case
            False -> holding fd
            True -> do
              logLine "The machine shuts down: draining its workers"
              trySync drain >>= either (logLine . ("Shutdown drain failed: " ++) . displayException) pure
              closeFd fd
              released
        released =
          next >>= \case
            True -> released
            False -> do
              logLine "The shutdown was cancelled: returning the workers"
              trySync resume >>= either (logLine . ("Return after the cancelled shutdown failed: " ++) . displayException) pure
              inhibit bus >>= holding
    holding lock

inhibit :: Client -> IO Fd
inhibit bus = do
  reply <- call_ bus (methodCall login1 manager "Inhibit") {methodCallDestination = Just logind, methodCallBody = map toVariant ["shutdown", "idr-kubernetes-drain", "Drain Kubernetes workers", "delay" :: String]}
  case methodReturnBody reply of
    [v] | Just fd <- fromVariant v -> pure fd
    _ -> fail "Logind returned no inhibitor"

nameOwner :: Client -> IO BusName
nameOwner bus = do
  reply <- call_ bus (methodCall "/org/freedesktop/DBus" "org.freedesktop.DBus" "GetNameOwner") {methodCallDestination = Just "org.freedesktop.DBus", methodCallBody = [toVariant (formatBusName logind)]}
  case methodReturnBody reply of
    [v] | Just name <- fromVariant v -> pure (busName_ name)
    _ -> fail "Unexpected owner of logind"
