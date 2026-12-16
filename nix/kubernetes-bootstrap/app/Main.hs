{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import API
import Authentication (prune)
import Control.Exception (throwIO)
import Control.Monad (filterM, foldM, forM, forM_, mfilter, unless, void, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson
import Data.ByteString qualified as B
import Data.IORef
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Election
import GHC.Generics (Generic)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (limitDescriptors)
import Plan
import Reader (open)
import Report
import System.Environment (getArgs, lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitWith)
import System.Timeout (timeout)
import Wait

main :: IO ()
main = do
  limitDescriptors
  getArgs >>= \case
    ["prepare", source, target] -> prepare source target
    "apply" : path : config : seconds : check -> do
      report <- lookupEnv "RUNTIME_DIRECTORY" >>= newReport
      plan <- load path
      digest <- T.pack . show . hashWith SHA256 <$> B.readFile path
      reader <- open config
      outcome <- newIORef "failed"
      let elected election = apply plan digest (API config election reader report) >>= writeIORef outcome
      result <- trySync (timeout (read seconds * 1000000) (campaign report check elected))
      case result of
        Right (Just ()) -> readIORef outcome >>= finish report
        Right Nothing -> do
          outdated <- superseded check
          when outdated $ do
            finish report "failed"
            fail "Timed out waiting for Kubernetes bootstrap. The cluster follows the newer declaration of another machine"
          logLine "Timed out waiting for Kubernetes bootstrap"
          finish report "unavailable"
          -- The recover unit repeats what did not fail with status 1.
          exitWith (ExitFailure 75)
        Left failure -> finish report "failed" >> throwIO failure
    ["authentication", declaration, config, metrics] -> prune declaration config metrics
    ["probe", config] -> do
      reader <- open config
      trySync (observe config reader systemNamespace) >>= \case
        Right (Just _) -> pure ()
        Right Nothing -> logLine "The API has no kube-system namespace" >> exitFailure
        Left e -> logLine (unwords (words (describe e))) >> exitFailure
    ["wait", path, config, level, revocation, seconds] -> do
      plan <- load path
      awaitRollout config plan (T.pack level) (revocation == "true") (read seconds)
    _ -> fail "Expected prepare, apply, authentication, probe or wait"

-- Immutable data binds a reservation to one API, and to the registry if the
-- first declaration had one. Only the progress annotation changes. The claim
-- UID identifies creations even when their POST replies were lost before the
-- next progress update.
data Progress = Progress
  { format :: Int,
    owner :: Text,
    target :: Text,
    generation :: Integer,
    attempt :: Text,
    -- Keep a receipt for unpinned creations through repeated elections.
    creating :: Maybe Text,
    complete :: Bool,
    -- False until any declaration has completed on this cluster.
    established :: Maybe Bool,
    pins :: Map.Map Text Text
  }
  deriving (Generic, FromJSON, ToJSON)

systemNamespace :: Value
systemNamespace = object ["apiVersion" .= String "v1", "kind" .= String "Namespace", "metadata" .= object ["name" .= String "kube-system"]]

claim :: Plan -> Text -> Value
claim plan system =
  object
    [ "apiVersion" .= String "v1",
      "kind" .= String "ConfigMap",
      "metadata" .= object ["name" .= String "idr-kubernetes-bootstrap", "namespace" .= String "kube-system"],
      "immutable" .= True,
      "data" .= object ["version" .= String "1", "cluster" .= cluster plan, "systemUID" .= system, "registry" .= maybe "" identity (header plan)]
    ]

progress :: Value -> IO Progress
progress live = do
  p <- either fail pure (eitherDecodeStrict' (T.encodeUtf8 (text (meta live) ["annotations", "idr.io/progress"])))
  let validReceipt = maybe True (\r -> not (complete p || T.null r)) (creating p)
  unless (format p == 1 && owner p == uid live && not (T.null (target p)) && not (T.null (attempt p)) && validReceipt && all (not . T.null) (pins p)) (fail "Invalid or replaced bootstrap claim")
  pure p

-- A new reservation does not yet know its UID. Missing progress is never
-- a reservation, and a copied progress record names the previous UID.
reserved :: Text
reserved = encodeText (object ["format" .= Number 1, "reserved" .= Bool True])

reserve :: API -> Plan -> Value -> IO Value
reserve api plan doc = do
  existing <- get api doc
  live <- case existing of
    Just found -> pure found
    Nothing -> do
      let registrar = object ["apiVersion" .= String "rbac.authorization.k8s.io/v1", "kind" .= String "ClusterRole", "metadata" .= object ["name" .= String "idr:worker-registrar"]]
          prerequisites = filter (\v -> kind v `elem` ["Namespace", "CustomResourceDefinition"]) (concat (infrastructure plan))
      forM_ (registrar : drainLock : isolationParameters : initial plan ++ enrollmentGrants plan ++ grants plan ++ prerequisites) $ \v -> do
        evidence <- get api v
        forM_ evidence $ \_ -> do
          raced <- get api doc
          case raced of
            Just _ -> again "Another candidate reserved bootstrap"
            Nothing -> fail ("Missing bootstrap claim with existing " ++ T.unpack (identity v))
      write api Nothing (annotate "idr.io/progress" reserved doc)
  let cluster' v = set "registry" Null (field v "data")
  unless (field live "immutable" == Bool True && cluster' live == cluster' doc) (fail "Bootstrap cluster identity conflict")
  pure live

apply :: Plan -> Text -> API -> IO Text
apply plan digest api@(API _ election _ report) = do
  (proposed, live) <- timed report "reservation" $ do
    system <- get api systemNamespace >>= maybe (again "Waiting for kube-system") pure
    let doc = claim plan (uid system)
    found <- reserve api plan doc
    pure (doc, found)
  since <- declaredAt election
  previous <-
    if text (meta live) ["annotations", "idr.io/progress"] == reserved
      then pure (Progress 1 (uid live) digest since (version live) Nothing False (Just False) Map.empty)
      else progress live
  let token = uid live
      receipt = if complete previous then version live else fromMaybe (attempt previous) (creating previous)
      doc = set "data" (field live "data") proposed
      -- The registry that the cluster has, and the only one that it can ever
      -- have, also when a declaration leaves it out. One that came after the
      -- claim is known by its record, the only one of a ConfigMap outside
      -- kube-system.
      registry p = listToMaybe (filter (not . T.null) [text live ["data", "registry"]] ++ [key | key <- Map.keys (pins p), "ConfigMap/" `T.isPrefixOf` key, not ("ConfigMap/kube-system/" `T.isPrefixOf` key)])
      current observed = do
        found <- get api doc
        pure (maybe False (\v -> uid v == token && version v == version observed) found)
      save observed next = do
        updated <- write api (Just observed) (annotate "idr.io/progress" (encodeText next) doc)
        confirmed <- progress updated
        unless (uid updated == token && toJSON confirmed == toJSON next) (fail "Bootstrap claim changed during update")
        pure updated
      -- What has to be created, now or again. A lost registry fails here.
      absent p = filterM gone (initial plan)
        where
          gone v = case Map.lookup (identity v) (pins p) of
            Nothing -> do
              when (complete p && (target p == digest || isJust (registry p) && (Just v == header plan || any ((== name v) . namespace) (header plan)))) (fail "Incomplete bootstrap UID inventory")
              pure True
            Just pinned
              | permanent plan v -> False <$ createOnce api (pure False) token True (Just pinned) v
              | otherwise ->
                  retryWhile report (held election) (settled api v) >>= \case
                    Nothing -> pure True
                    Just found -> (uid found /= pinned) <$ owned token Nothing v found
      pin (observed, p) v = do
        when (Map.member (identity v) (pins p)) (logLine ("Creating the missing " ++ T.unpack (identity v) ++ " again"))
        actual <- createOnce api (current observed) token (permanent plan v) Nothing v
        let next = p {pins = Map.insert (identity v) actual (pins p)}
        updated <- save observed next
        pure (updated, next)
      -- An announced object may not exist, or may not be ours.
      recorded p key found = case mfilter (/= announcement) (Map.lookup key (pins p)) of
        Nothing -> pure False
        Just pinned
          | uid found == pinned || Set.member (uid found) (approvedReplacements plan) -> pure True
          -- A candidate may have completed a create but lost the reply or
          -- its lease before saving the new UID. A completed attempt's
          -- annotations, copied to another object, cannot authorize it.
          | claimed token found && text (meta found) ["annotations", "idr.io/bootstrap-attempt"] == receipt -> pure True
          | otherwise -> fail (T.unpack key ++ " was replaced. Review the object before adding its UID " ++ T.unpack (uid found) ++ " to approvedReplacements.")
      installWave observed p wave = foldM applyObject p wave
        where
          applyObject active v = do
            let key = infrastructureKey v
            actual <- provision api (current observed) token receipt (recorded active key) v
            pure active {pins = Map.insert key actual (pins active)}
      -- Grants and policies, wherever the declaration has them, and
      -- infrastructure that holds no data. They are announced like an
      -- inventory's objects, before the first is installed.
      withdrawableKeys = Set.fromList (filter (isJust . withdrawable) (map identity (enrollmentGrants plan ++ grants plan) ++ map infrastructureKey (maybe [] policies (isolation plan) ++ concat (infrastructure plan))))
      -- Of a state namespace, only the Pod Security level changes later.
      spaces = [set "metadata" (object ["name" .= name v, "labels" .= field (meta v) "labels"]) v | v <- initial plan, kind v == "Namespace", not (permanent plan v)]
      slot inventory v = "inventory/" <> inventory <> "/" <> identity v
      -- These objects grant authority. Announce each one first, so that a
      -- later declaration also withdraws what an interrupted attempt left.
      announce (observed, p) = do
        let keys = [slot i v | (i, declared) <- Map.toList (inventories plan), v <- objects declared]
            next = p {pins = foldr (\key -> Map.insertWith (\_ old -> old) key announcement) (pins p) keys}
        if Map.size (pins next) == Map.size (pins p)
          then pure (observed, p)
          else (\updated -> (updated, next)) <$> save observed next
      installInventory observed p (inventory, declared) = foldM applyOne p (objects declared)
        where
          applyOne active v = do
            resolved <- resolveNamespaces api (pins active) v
            let key = slot inventory v
            actual <- provision api (current observed) token receipt (recorded active key) resolved
            pure active {pins = Map.insert key actual (pins active)}
      -- What an inventory dropped, then what else the declaration left out.
      withdraw observed p = do
        dropped <- fmap concat . forM (Map.toList (inventories plan)) $ \(inventory, declared) -> do
          let prefix = "inventory/" <> inventory <> "/"
              listed = map (slot inventory) (objects declared)
          forM [(key, ident) | (key, ident) <- Map.toList (pins p), prefix `T.isPrefixOf` key, key `notElem` listed] $ \(key, ident) ->
            maybe (fail "Invalid inventory record") (\w -> pure (key, ident, w)) (inventoryEntry declared (T.drop (T.length prefix) key))
        let undeclared = map snd (sortOn fst [(rank, (key, ident, w)) | (key, ident) <- Map.toList (pins p), Set.notMember key withdrawableKeys, Just (rank, w) <- [withdrawable key]])
            omitted = dropped ++ undeclared
            remaining = foldr (\(key, _, _) -> Map.delete key) (pins p) omitted
            retained = Set.fromList (filter (/= announcement) (Map.elems remaining))
        forM_ omitted $ \(_, ident, w) -> remove api (current observed) token retained w ident
        pure p {pins = remaining}
      install observed p v = do
        let key = identity v
        actual <- grant api (current observed) token receipt (recorded p key) v
        pure p {pins = Map.insert key actual (pins p)}
      -- What somebody changed, replaced or deleted since. An object that
      -- cannot be read counts too, as one whose definition is gone.
      damaged p =
        fmap (Set.fromList . map (infrastructureKey . snd)) . filterM (fmap (either (const True) id) . trySync . differs) $
          [(infrastructureKey v, v) | v <- maybe [] policies (isolation plan) ++ concat (infrastructure plan)]
            ++ [(identity v, v) | v <- enrollmentGrants plan ++ grants plan ++ spaces]
            ++ [(slot i v, v) | (i, declared) <- Map.toList (inventories plan), v <- objects declared]
        where
          differs (key, v) = do
            wanted <- resolveNamespaces api (pins p) v
            current' <- get api wanted
            pure (maybe True (\found -> Map.lookup key (pins p) /= Just (uid found) || not (covers wanted found)) current')
  when (target previous /= digest && generation previous >= since) (fail "Refusing a superseded bootstrap declaration")
  unless (all (\known -> all ((== known) . identity) (header plan)) (registry previous)) (fail "Bootstrap registry identity conflict")
  -- Check the old pins before adding a namespace or recording a new
  -- target. A broken registry must leave the last success untouched.
  (missing, unchanged, broken, loosened) <- timed report "checks" $ do
    missing <- absent previous
    let unchanged = complete previous && target previous == digest
    broken <- if unchanged then damaged previous else pure Set.empty
    loosened <- if unchanged then altered api (isolation plan) else pure False
    pure (missing, unchanged, broken, loosened)
  if unchanged && null missing && Set.null broken && not loosened
    then do
      if since > generation previous
        then void (save live previous {generation = since})
        else do
          same <- current live
          unless same (again "Bootstrap changed while verifying completion")
      pure "unchanged"
    else do
      -- Without a change of the declaration, only what differs is applied.
      let due v = not unchanged || infrastructureKey v `Set.member` broken
          announced = foldr (\key -> Map.insertWith (\_ old -> old) key announcement) (pins previous) (Set.toList withdrawableKeys)
          next = previous {target = digest, generation = max since (generation previous), attempt = version live, creating = Just receipt, complete = False, pins = announced}
      forM_ (Set.toList broken) $ \key -> logLine ("Applying " ++ T.unpack key ++ " again")
      acquired <- save live next
      (observed, pinnedNext) <- timed report "creation" (foldM pin (acquired, next) missing)
      -- Exceptions precede the infrastructure that needs them.
      let isolating = isolate api (current observed) token (established next == Just False) Widened
          key = identity isolationParameters
      (ready, narrow) <- timed report "isolation" $ case isolation plan of
        Nothing -> do
          forM_ (Map.lookup key (pins pinnedNext)) (const (isolating Nothing))
          pure (pinnedNext, False)
        Just declared -> do
          (actual, remaining) <- isolating (Just declared)
          policed <- installWave observed pinnedNext {pins = Map.insert key actual (pins pinnedNext)} (filter due (policies declared))
          confirmIsolation api (current observed) (params declared)
          pure (policed, remaining)
      let waves = map (filter due) (infrastructure plan)
          later = takeWhile (not . any (requiresRole (enrollmentGrants plan))) (reverse waves)
          (early, remaining) = splitAt (length waves - length later) waves
      installed <- timed report "infrastructure" $ do
        prerequisites <- foldM (installWave observed) ready early
        enrolled <- foldM (install observed) prerequisites (filter due (enrollmentGrants plan))
        foldM (installWave observed) enrolled remaining
      permitted <- timed report "grants" $ do
        permitted <- foldM (install observed) installed (filter due (grants plan))
        permitted <$ forM_ (filter due spaces) (relabel api (current observed))
      (record, granted) <- announce (observed, permitted)
      inventoried <- timed report "inventories" (foldM (installInventory record) granted [(i, declared {objects = filter due (objects declared)}) | (i, declared) <- Map.toList (inventories plan)])
      deleted <- absent ready
      unless (null deleted) (again "Objects were deleted during bootstrap")
      when narrow $ timed report "isolation" $ forM_ (isolation plan) $ \declared -> do
        _ <- isolate api (current record) token False Final (Just declared)
        confirmIsolation api (current record) (params declared)
      -- Withdraw only once everything else in this declaration is in place.
      kept <- timed report "withdrawal" (withdraw record inventoried)
      void (save record kept {complete = True, creating = Nothing, established = Just True})
      pure (if unchanged then "repaired" else "installed")
