{-# LANGUAGE OverloadedStrings #-}

-- Machine access must be published even when there are no live workloads:
-- the first registration needs it and the last removal withdraws access.
module IDR.Mesh.Access (follow) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_, mapConcurrently_, race_)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, readTVarIO, retry, writeTVar)
import Control.Monad (forever, unless, void, when)
import Data.Aeson (Value, encode, withObject, (.:))
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Mesh.Common (describe, logLine, optionalFile, readJson, trySync)
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Identity (MeshPrefix, lowerHex, meshPrefixText)
import System.Timeout (timeout)

data Request = Request Text ByteString deriving (Eq)

-- The controller checks the signature against its own trust and enrollment.
-- Preserve the signed payload byte for byte inside its envelope.
requests :: Value -> Parser (Map MeshPrefix Request)
requests = withObject "mesh access" $ \o -> do
  version <- o .: "version"
  unless (version == (1 :: Int)) $ fail "Unknown mesh access format"
  entries <- o .: "declarations" >>= mapM request
  let byMesh = Map.fromList entries
  unless (Map.size byMesh == length entries) $ fail "Duplicate mesh access declaration"
  pure byMesh
  where
    request = withObject "mesh access declaration" $ \o -> do
      prefix <- o .: "ipv6Prefix"
      machine <- o .: "machine"
      unless (lowerHex 12 machine) $ fail "Invalid machine ID"
      envelope <- o .: "envelope" :: Parser Value
      let key = "/idr/mesh/" <> meshPrefixText prefix <> "/access/" <> machine <> "/request"
      pure (prefix, Request key (BL.toStrict (encode envelope)))

follow :: TVar Int -> Map MeshPrefix E.Connector -> IO ()
follow reloads clusters = do
  desired <- newTVarIO Map.empty
  concurrently_ (load desired) (mapConcurrently_ (publish desired) (Map.toList clusters))
  where
    readAccess = do
      raw <- optionalFile (readJson "/etc/idr-mesh/access.json")
      found <- maybe (pure Map.empty) (either fail pure . parseEither requests) raw
      unless (Map.null (Map.difference found clusters)) $ fail "Unknown mesh in access declarations"
      pure found

    load desired = forever $ do
      before <- readTVarIO reloads
      result <- trySync readAccess
      (next, delay) <- case result of
        Left err -> (Map.empty, 5000000) <$ logLine ("Cannot read mesh access declarations: " ++ describe err)
        Right found -> pure (found, 300000000)
      -- On a bad or missing file stop publishing stale requests. No host
      -- removes the controller's last accepted declaration by going away.
      atomically $ writeTVar desired next
      void $ timeout delay (atomically (readTVar reloads >>= check . (/= before)))

    publish desired (prefix, connector) = forever $ do
      let current = Map.lookup prefix <$> readTVar desired
      wanted <- atomically (current >>= maybe retry pure)
      let changed = atomically (current >>= check . (/= Just wanted))
      -- A reload interrupts an obsolete dial, retry or wait immediately.
      race_ changed $ do
        result <- trySync (E.withMeshEtcd connector (submit wanted))
        case result of
          Left err -> do
            let mesh = T.unpack (meshPrefixText prefix)
            if E.permissionDenied err
              then logLine ("Waiting for permission to publish mesh access for " ++ mesh)
              else logLine ("Cannot publish mesh access for " ++ mesh ++ ": " ++ describe err)
            threadDelay 5000000
          Right () -> pure ()

-- The request has an exact-key grant, so a prefix watch would exceed the
-- machine's permissions. Recheck the persistent key to recover an empty store.
submit :: Request -> E.Client -> IO ()
submit (Request key body) client = forever $ do
  existing <- E.readPoint client key
  unless (maybe False same existing) $ do
    let expected = maybe (E.Missing key) (E.Modified key . E.entryRevision) existing
    committed <- E.transaction client [expected] [E.Put key body Nothing]
    when (isNothing committed) $ fail "Mesh access request changed concurrently"
    logLine ("Published " ++ T.unpack key)
  -- Reuse the authenticated connection before HTTP/2's 30s idle timeout.
  threadDelay 20000000
  where
    same entry = E.entryValue entry == body && isNothing (E.entryLease entry)
