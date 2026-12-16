{-# LANGUAGE OverloadedStrings #-}

-- Standalone Pods have no controller. Offer the ones that carry the current
-- declaration for replacement, and create a successor once a requested
-- eviction has stopped the original.
module Pods (keepPods) where

import API
import Control.Concurrent (threadDelay)
import Control.Monad (forM, forever, unless, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time
import IDR.Common.Log (describe, logLine, trySync)
import Plan
import System.Timeout (timeout)

-- The digest ties an offer to this declaration. The preview asks the API
-- whether applying the declaration would change the live Pod.
keepPods :: API -> Text -> Plan -> (Scope -> Value -> Value -> IO Bool) -> (Scope -> Value -> IO ()) -> IO ()
keepPods api digest plan unchanged create = unless (null declared) $ do
  verdicts <- newIORef Map.empty
  complaints <- newIORef Map.empty
  renewed <- newIORef Map.empty
  forever $ do
    -- One namespace in trouble must not stop the offers of another.
    busy <- forM (nub (map (namespace . fst) declared)) $ \ns -> do
      result <- trySync (attend verdicts renewed ns)
      let message = either describe (const "") result
      previous <- Map.findWithDefault "" ns <$> readIORef complaints
      when (message /= "" && message /= previous) (logLine (T.unpack ns ++ ": " ++ message))
      modifyIORef' complaints (Map.insert ns message)
      pure (either (const False) id result)
    threadDelay (if or busy then 3000000 else 20000000)
  where
    declared = [(s, v) | s <- scopes plan, not (T.null (namespace s)), v <- resources s, apiVersion v == "v1", kind v == "Pod"]
    mine v = annotation v "idr.io/state" == owner plan && null (items (field (metadata v) "ownerReferences")) && field (metadata v) "deletionTimestamp" == Null
    -- Cheap while nobody requests a replacement: one list, and the offer
    -- once a minute. Returns whether a replacement is under way.
    attend verdicts renewed ns = do
      let local = [(s, v) | (s, v) <- declared, namespace s == ns]
          root = "/api/v1/namespaces/" <> ns <> "/pods"
      requests <- items . (`field` "items") <$> get api ("/apis/idr.io/v1/namespaces/" <> ns <> "/podreplacements")
      let active = [r | r <- requests, txt r ["spec", "pod", "name"] `elem` map (name . snd) local, txt r ["status", "phase"] `elem` ["Evicting", "Replacing"]]
      now <- getCurrentTime
      due <- maybe True (\t -> diffUTCTime now t > 60) . Map.lookup ns <$> readIORef renewed
      when (due || not (null active)) $ do
        pods <- items . (`field` "items") <$> get api root
        lease <- lookupObject api (leases ns <> "/idr-publisher")
        let offers = maybe Null (\v -> if annotation v "idr.io/declaration" == digest then maybe Null id (decodeStrictText (annotation v "idr.io/pods")) else Null) lease
            offeredUID desired = txt offers [Key.fromText (name desired)]
            live desired = [v | v <- pods, name v == name desired]
        current <- forM local $ \(scope, desired) -> case live desired of
          v : _ | mine v -> do
            known <- Map.lookup (uid v, rv v) <$> readIORef verdicts
            ok <- maybe (unchanged scope desired v) pure known
            modifyIORef' verdicts (Map.insert (uid v, rv v) ok . Map.filterWithKey (\(ident, _) _ -> ident /= uid v))
            pure (if ok then Just (name desired, uid v) else Nothing)
          -- An offered Pod can take long to stop.
          v : _ -> pure (if uid v == offeredUID desired then Just (name desired, uid v) else Nothing)
          [] -> do
            let offered = offeredUID desired
                requested r = txt r ["spec", "pod", "name"] == name desired && txt r ["spec", "pod", "uid"] == offered && txt r ["status", "phase"] == "Replacing"
            if not (T.null offered) && any requested active
              then do
                -- Within the time that the offers of other namespaces stay valid
                timeout 30000000 (verifyScope api (owner plan) scope) >>= maybe (fail ("Cannot recreate Pod " ++ T.unpack (name desired) ++ " yet. The namespace's admission policy is not confirmed")) pure
                logLine ("Recreating Pod " ++ T.unpack (ns <> "/" <> name desired))
                create scope desired
                pure Nothing
              else
                -- Keep the offer, so that a restart here finds it again.
                pure (if T.null offered then Nothing else Just (name desired, offered))
        offer ns lease now (catMaybes current)
        modifyIORef' renewed (Map.insert ns now)
      pure (not (null active))
    leases ns = "/apis/coordination.k8s.io/v1/namespaces/" <> ns <> "/leases"
    offer ns lease now current = do
      let body =
            object
              [ "apiVersion" .= String "coordination.k8s.io/v1",
                "kind" .= String "Lease",
                "metadata" .= object ["name" .= String "idr-publisher", "namespace" .= ns, "annotations" .= object ["idr.io/pods" .= T.decodeUtf8 (BL.toStrict (encode (object [Key.fromText k .= v | (k, v) <- current]))), "idr.io/declaration" .= digest]],
                "spec" .= object ["holderIdentity" .= owner plan, "leaseDurationSeconds" .= (150 :: Int), "renewTime" .= formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%6QZ" now]
              ]
      _ <- case lease of
        Nothing -> request api Create (leases ns) body >>= success (leases ns)
        Just _ -> request api Apply (leases ns <> "/idr-publisher?fieldManager=" <> owner plan <> "&force=true") body >>= success (leases ns)
      pure ()
