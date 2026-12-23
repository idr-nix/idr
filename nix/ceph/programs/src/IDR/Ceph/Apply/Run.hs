{-# LANGUAGE OverloadedStrings #-}

-- Applies the declared state of the cluster, on the machine that holds the
-- service's lease, again and again: what a pass could not do, as before the
-- monitors have a quorum, the next one does.
module IDR.Ceph.Apply.Run (run) where

import Control.Monad (forM, forever, unless, void, when)
import Data.Aeson (FromJSON (..), eitherDecodeStrict', object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Ceph.Apply.Cluster
import IDR.Ceph.Apply.Declared
import IDR.Ceph.Apply.Plan
import IDR.Ceph.Command (answered, consult)
import IDR.Ceph.Mesh (pause)
import IDR.Ceph.Types
import IDR.Common.File (Durability (..), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (ChildStderr (CloseStderr), limitDescriptors, readProcessBytes)
import IDR.Common.State (encodeState)
import System.Exit (ExitCode (ExitSuccess))

-- {"version": 1, "held": ..., "until": ...}
data Lease = Lease Bool Integer

instance FromJSON Lease where
  parseJSON = withObject "lease" $ \o -> thisVersion o >> (Lease <$> o .: "held" <*> o .: "until")

holdsLease :: Declared -> IO Bool
holdsLease declared = do
  written <- readOptionalFile (lease declared)
  time <- floor <$> getPOSIXTime
  pure $ case written >>= either (const Nothing) Just . eitherDecodeStrict' of
    Just (Lease held until') -> held && time < until'
    Nothing -> False

-- While a deployment has reached only some of the machines, or one missed
-- it, their declarations differ. The cluster follows the one that came last,
-- as the mesh tells: a machine with another applies nothing, and so takes
-- nothing back. Fails with the mesh's answer otherwise.
following :: Declared -> IO ()
following declared = do
  let command :| rest = check declared
  (status, answer) <- readProcessBytes CloseStderr command rest
  unless (status == ExitSuccess) $
    fail ("This machine's declaration is not applied: " ++ T.unpack (T.strip (TE.decodeUtf8Lenient answer)))

-- One pass: whether the cluster was as declared, or every step succeeded.
pass :: Declared -> IO (Bool, Int, [(Text, [Name])])
pass declared = do
  secrets <- readSecrets declared
  -- The secrets are of this declaration: while a deployment has written only
  -- one of the two, nothing is planned, and so nothing removed, from a pair
  -- that does not match.
  unless (M.keys (granted secrets) == sort (entityNames declared) && M.map M.keys (rgwKeys secrets) == M.map sort (accessKeys declared) && M.keys (dashboardHashes secrets) == maybe [] (M.keys . dashboardUsers) (dashboard declared) && isJust (systemSecret secrets) == isJust (rgwSite declared >>= systemAccess)) $
    fail "The secrets are not those of the declared entities and users yet"
  following declared
  cluster <- observe declared
  first <- steps secrets cluster (plan OfCluster declared secrets cluster)
  services <- observeServices declared cluster
  second <- steps secrets services (plan OfServices declared secrets services)
  -- What a service could not tell is told, once the others had their steps.
  unless (null (unobserved services)) $ fail (unwords (map (++ ";") (unobserved services)))
  pure (and (first ++ second), length first + length second, undeclared declared services)
  where
    -- Each step only while this machine holds the lease: another may have
    -- taken over meanwhile, with a newer declaration.
    steps secrets observed planned = forM planned $ \step -> do
      leader <- holdsLease declared
      unless leader $ fail "The lease went to another machine: the pass ends"
      following declared
      logLine ("Ceph: " ++ describeStep step)
      outcome <- trySync (execute declared secrets observed step)
      either (\failure -> False <$ logLine ("Ceph: " ++ describeStep step ++ ": " ++ describe failure)) (const (pure True)) outcome

run :: FilePath -> IO ()
run path = do
  limitDescriptors
  reported <- newIORef []
  -- What the last pass failed with. The first one is as after a failure.
  failed <- newIORef (Just "")
  -- How many passes in a row changed something.
  streak <- newIORef (0 :: Int)
  forever $ do
    declared <- readDeclared path
    leader <- holdsLease declared
    if not leader
      then pause 5
      else do
        before <- readIORef failed
        outcome <- fmap (either (Left . describe) id) . trySync $ do
          -- Unless the last pass succeeded, the monitors may have no quorum,
          -- as while the cluster forms.
          reached <- if isNothing before then pure (Right ()) else void . answered "mon." <$> consult (arguments declared ++ ["fsid"]) BS.empty
          case reached of
            Left reason -> pure (Left ("waiting for " ++ reason))
            Right () -> Right <$> pass declared
        time <- floor <$> getPOSIXTime :: IO Integer
        (ok, changed) <- case outcome of
          -- What keeps failing the same way is told once.
          Left reason -> do
            when (Just reason /= before) $ do
              writeIORef failed (Just reason)
              logLine ("Ceph: " ++ reason)
            pure (False, 0 :: Int)
          Right (ok, changed, left) -> do
            writeIORef failed Nothing
            previous <- readIORef reported
            let listed = [(kind, names) | (kind, names) <- left, not (null names)]
            when (listed /= previous) $ do
              writeIORef reported listed
              unless (null listed) $
                logLine ("Ceph: kept although undeclared: " ++ unwords [T.unpack kind ++ " " ++ nameString name | (kind, names) <- listed, name <- names])
            pure (ok, changed)
        file <- privateFile (status declared)
        write Atomic (Just 0o644) file (encodeState 1 (object ["time" .= time, "ok" .= ok, "changed" .= changed]))
        -- At once again after changes, which may let the next steps go: a
        -- pool's images follow the pool; but not for long, as a change that
        -- never settles would repeat. Soon again after a failure, as while
        -- the cluster forms.
        changes <- if ok && changed > 0 then (+ 1) <$> readIORef streak else pure 0
        writeIORef streak changes
        pause (if not ok then 10 else if changed == 0 then 60 else if changes <= 5 then 2 else 10)
