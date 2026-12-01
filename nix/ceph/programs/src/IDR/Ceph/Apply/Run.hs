{-# LANGUAGE OverloadedStrings #-}

-- Applies the declared state of the cluster, on the machine that holds the
-- service's lease, again and again: what a pass could not do, as before the
-- monitors have a quorum, the next one does.
module IDR.Ceph.Apply.Run (run) where

import Control.Monad (forM, forever, unless, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson (FromJSON (..), ToJSON (..), eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Ceph.Apply.Cluster
import IDR.Ceph.Apply.Declared
import IDR.Ceph.Apply.Plan
import IDR.Ceph.Mesh (pause)
import IDR.Ceph.Types
import IDR.Common.File (Durability (..), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Common.Process (limitDescriptors)
import IDR.Common.State (encodeState)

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

-- A declaration with its secrets, and since when a machine has it: the time
-- of the deployment that brought it there.
data Version = Version {of' :: Text, since :: Integer}

instance FromJSON Version where
  parseJSON = withObject "declaration" $ \o -> Version <$> o .: "declaration" <*> o .: "since"

instance ToJSON Version where
  toJSON v = object ["declaration" .= of' v, "since" .= since v]

-- This machine's, which it notes when it first sees it.
ownDeclaration :: Declared -> IO Version
ownDeclaration declared = do
  secrets <- BS.readFile (auth declared)
  noted <- readOptionalFile (record declared)
  time <- floor <$> getPOSIXTime
  let mine = declaration declared <> ":" <> T.pack (show (hashWith SHA256 secrets))
  case noted >>= either (const Nothing) Just . eitherDecodeStrict' of
    Just known | of' known == mine -> pure known
    _ -> do
      let new = Version mine time
      file <- privateFile (record declared)
      new <$ write Durable (Just 0o640) file (BL.toStrict (encode new))

-- While a deployment has reached only some of the machines, or one missed
-- it, their declarations differ. The cluster follows the one that came
-- last: every machine with monitors tells the cluster its own when that is
-- later than the cluster's, also while another machine applies, and a
-- machine whose declaration the cluster does not follow applies nothing,
-- and so takes nothing back. Whether the cluster follows this machine's.
latest :: Declared -> IO Bool
latest declared = do
  mine <- ownDeclaration declared
  noted <- accepted declared
  case noted >>= either (const Nothing) Just . eitherDecodeStrict' . TE.encodeUtf8 of
    Just taken
      | of' taken == of' mine -> pure True
      | since taken >= since mine -> pure False
    _ -> True <$ accept declared (TE.decodeUtf8 (BL.toStrict (encode mine)))

-- One pass: whether the cluster was as declared, or every step succeeded.
pass :: Declared -> IO (Bool, Int, [(Text, [Name])])
pass declared = do
  secrets <- readSecrets declared
  -- The secrets are of this declaration: while a deployment has written only
  -- one of the two, nothing is planned, and so nothing removed, from a pair
  -- that does not match.
  unless (M.keys (granted secrets) == sort (entityNames declared) && M.map M.keys (rgwKeys secrets) == M.map sort (accessKeys declared) && M.keys (dashboardHashes secrets) == maybe [] (M.keys . dashboardUsers) (dashboard declared) && isJust (systemSecret secrets) == isJust (rgwSite declared >>= systemAccess)) $
    fail "The secrets are not those of the declared entities and users yet"
  followed <- latest declared
  unless followed $ fail "The cluster follows a later declaration, from another machine: this machine's is not applied"
  cluster <- observe declared
  checked <- (floor <$> getPOSIXTime :: IO Integer) >>= newIORef
  first <- steps checked secrets cluster (plan OfCluster declared secrets cluster)
  services <- observeServices declared cluster
  second <- steps checked secrets services (plan OfServices declared secrets services)
  -- What a service could not tell is told, once the others had their steps.
  unless (null (unobserved services)) $ fail (unwords (map (++ ";") (unobserved services)))
  pure (and (first ++ second), length first + length second, undeclared declared services)
  where
    -- Each step only while this machine holds the lease: another may have
    -- taken over meanwhile, with a newer declaration.
    steps checked secrets observed planned = forM planned $ \step -> do
      leader <- holdsLease declared
      unless leader $ fail "The lease went to another machine: the pass ends"
      -- Only while the cluster still follows this declaration: another
      -- machine may have told it a later one meanwhile. Asked again before
      -- what takes access away, and else every ten seconds.
      time <- floor <$> getPOSIXTime
      before <- readIORef checked
      when (destructive step || time - before >= (10 :: Integer)) $ do
        followed <- latest declared
        unless followed $ fail "The cluster follows a later declaration, from another machine: the pass ends"
        writeIORef checked time
      logLine ("Ceph: " ++ describeStep step)
      outcome <- trySync (execute declared secrets observed step)
      either (\failure -> False <$ logLine ("Ceph: " ++ describeStep step ++ ": " ++ describe failure)) (const (pure True)) outcome

run :: FilePath -> IO ()
run path = do
  limitDescriptors
  reported <- newIORef []
  failed <- newIORef ""
  turns <- newIORef (0 :: Int)
  -- How many passes in a row changed something.
  streak <- newIORef (0 :: Int)
  forever $ do
    declared <- readDeclared path
    leader <- holdsLease declared
    if not leader
      then do
        -- This machine's declaration is noted when it comes, and told to
        -- the cluster now and then, when the cluster can be asked.
        turn <- readIORef turns
        writeIORef turns ((turn + 1) `mod` 6)
        _ <- trySync (if turn == 0 then () <$ latest declared else () <$ ownDeclaration declared)
        pause 5
      else do
        outcome <- trySync (pass declared)
        time <- floor <$> getPOSIXTime :: IO Integer
        (ok, changed) <- case outcome of
          -- What keeps failing the same way is told once.
          Left failure -> do
            before <- readIORef failed
            when (describe failure /= before) $ do
              writeIORef failed (describe failure)
              logLine ("Ceph: " ++ describe failure)
            pure (False, 0 :: Int)
          Right (ok, changed, left) -> do
            writeIORef failed ""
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
