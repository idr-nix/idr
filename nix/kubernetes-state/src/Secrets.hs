{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- A program reads a Secret through its environment only when it starts. A
-- digest of that Secret's declared data in the Pod template starts a
-- rollout when the data changes. Through a volume the file changes in
-- place, so a workload asks for the rollout with an annotation. The digest
-- is keyed, so that the template reveals nothing about the data.
module Secrets (rollOnSecrets, previewRollouts) where

import API
import Control.Monad (forM)
import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC (..), hmac)
import Crypto.Random (getRandomBytes)
import Data.Aeson
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Plan

-- Every apply stamps the workloads again, also a rollback, so the receipt
-- carries no digests.
rollOnSecrets :: API -> Plan -> IO Plan
rollOnSecrets api plan = do
  stamp <- rollouts api CreateMissing plan
  stamped <- forM (scopes plan) $ \s -> do
    docs <- mapM (stamp (namespace s)) (resources s)
    pure s {resources = docs}
  pure plan {scopes = stamped}

data Keys = ExistingOnly | CreateMissing

-- A check renders only those objects that could have been applied by
-- another publisher. Share one lookup per namespace within each pass.
previewRollouts :: API -> Plan -> IO (Text -> Value -> IO Value)
previewRollouts api = rollouts api ExistingOnly

rollouts :: API -> Keys -> Plan -> IO (Text -> Value -> IO Value)
rollouts api keys plan = do
  cached <- newIORef Map.empty
  let declared = Map.fromList [(namespace s, secrets s) | s <- scopes plan]
      secrets s = Map.fromList [(name v, field v "data") | v <- resources s, apiVersion v == "v1", kind v == "Secret"]
      used ns w
        | apiVersion w == "apps/v1" && kind w `elem` ["Deployment", "StatefulSet", "DaemonSet"] =
            Map.restrictKeys (Map.findWithDefault Map.empty ns declared) (references (annotation w "idr.io/restart-on-secret-change" == "true") w)
        | otherwise = Map.empty
      stamp ns w
        | Map.null values = pure w
        | otherwise = do
            key <-
              Map.lookup ns <$> readIORef cached >>= \case
                Just key -> pure key
                Nothing -> do
                  key <- digestKey api keys ns
                  key <$ modifyIORef' cached (Map.insert ns key)
            let digest = T.pack (show (hmacGetDigest (hmac key (BL.toStrict (encode values)) :: HMAC SHA256)))
            pure (put "spec" (put "template" (annotate secretsAnnotation digest (at w ["spec", "template"])) (field w "spec")) w)
        where
          values = used ns w
  pure stamp

-- The key stays in the namespace, so that every publisher of the
-- declaration, a runner without state included, computes the same digests.
-- Whoever can read it can read the Secrets themselves. It carries no
-- idr.io/state, so cleanup leaves it alone.
digestKey :: API -> Keys -> Text -> IO B.ByteString
digestKey api keys ns = do
  root <- collection api ns "v1" "Secret"
  let path = root <> "/" <> secretsKeyName
  untilReady $
    lookupObject api path >>= \case
      Just v -> case Base64.decode (T.encodeUtf8 (txt v ["data", "key"])) of
        Right key | B.length key == 32 -> pure key
        _ -> fail ("Invalid digest key at " ++ T.unpack path)
      Nothing | ExistingOnly <- keys -> fail ("Missing digest key at " ++ T.unpack path)
      Nothing -> do
        fresh <- getRandomBytes 32
        let body =
              object
                [ "apiVersion" .= String "v1",
                  "kind" .= String "Secret",
                  "type" .= String "Opaque",
                  "metadata" .= object ["name" .= secretsKeyName, "namespace" .= ns],
                  "data" .= object ["key" .= T.decodeUtf8 (Base64.encode fresh)]
                ]
        -- Another publisher's creation conflicts, and the next round reads
        -- its key.
        _ <- writeObject api Create root body
        fresh <$ changed api "created" path

-- The Secrets that a workload's Pods read, through their environment and,
-- if asked, through volumes.
references :: Bool -> Value -> Set.Set Text
references volumes w = Set.fromList (environment ++ if volumes then mounted else [])
  where
    spec = at w ["spec", "template", "spec"]
    containers = concatMap (items . field spec) ["initContainers", "containers"]
    environment = [txt e ["valueFrom", "secretKeyRef", "name"] | c <- containers, e <- items (field c "env")] ++ [txt e ["secretRef", "name"] | c <- containers, e <- items (field c "envFrom")]
    mounted = [txt v ["secret", "secretName"] | v <- items (field spec "volumes")] ++ [txt p ["secret", "name"] | v <- items (field spec "volumes"), p <- items (at v ["projected", "sources"])]
