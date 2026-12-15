{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

-- A readiness key has the lifetime of its registration. All comparisons
-- belong to one etcd transaction and no application credentials leave the
-- machine.
module IDR.Mesh.Instance.Readiness
  ( Mode (..),
    identify,
    localReport,
    observe,
    permitsLease,
  )
where

import Control.Concurrent.STM (TVar, writeTVar)
import Control.Monad (guard, unless)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text (Text)
import Effectful
import Effectful.Concurrent (Concurrent, threadDelay)
import Effectful.Concurrent.STM (atomically, readTVarIO)
import IDR.Common.Readiness qualified as Health
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Effect (Etcd, readSnapshot, sameCluster, transaction)
import IDR.Mesh.Identity qualified as I
import IDR.Mesh.Instance.Journal qualified as J
import IDR.Mesh.PublicKey (PublicKey)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.UnitState qualified as Unit

data Mode = Systemd | Checked

identify :: Bool -> Mode
identify checked = if checked then Checked else Systemd

type Monitoring es = (Etcd :> es, Concurrent :> es, IOE :> es)

-- Polling includes the freshness deadline. Only changes to the result are
-- published, so a probe heartbeat does not wake every consumer in the mesh.
observe :: (Monitoring es) => (String -> IO (Maybe Unit.UnitState)) -> String -> J.Attempt -> E.Lease -> Mode -> TVar (Maybe Text) -> Eff es ()
observe query unit attempt lease mode usable = watch Nothing
  where
    ownKey = J.publicKey attempt
    ownId = J.instanceId attempt
    prefix = J.meshPrefix attempt
    service = J.serviceId attempt
    ownRegistration = I.instanceKey prefix service ownId
    usableAs = atomically . writeTVar usable
    watch previous = do
      current@(h, stopped) <- liftIO (localReport query mode unit ownKey)
      -- Stop campaigning locally before a slow or failed etcd write.
      unless (R.eligible (R.readiness h)) (usableAs Nothing)
      let key = R.healthKey prefix service ownId
          contents = BL.toStrict (encode h)
      published <-
        if previous == Just current
          then pure True
          else sameCluster $ do
            -- A manual stop has no successor to finish a drain. Release
            -- that turn with the inactive report, never between stop and
            -- start of a restart job or for another maintenance operation.
            let turn = R.restartKey prefix service
            (_, (reg, old, held)) <- readSnapshot ((,,) <$> E.point ownRegistration <*> E.point key <*> E.point turn)
            case reg of
              Just e | owns e -> do
                let retire = do
                      ticket <- held
                      t <- decodeStrict' (E.entryValue ticket) >>= parseMaybe R.parseDrain
                      guard (maybe True (== R.oldInvocation t) (R.invocation h))
                      guard (stopped && R.instanceId t == ownId && R.publicKey t == ownKey && ownsTurn ticket)
                      pure ticket
                    ownsTurn ticket = E.entryLease ticket == Just (E.leaseId lease)
                    checks = E.Modified ownRegistration (E.entryRevision e) : unchanged key old : [E.Modified turn (E.entryRevision t) | Just t <- [retire]]
                    currentReport e' = E.entryLease e' == Just (E.leaseId lease) && E.entryValue e' == contents
                if any currentReport old && not (isJust retire)
                  then pure True
                  else isJust <$> transaction checks (E.Put key contents (Just (E.leaseId lease)) : [E.Delete turn | isJust retire])
              _ -> pure False
      usableAs (if published && R.eligible (R.readiness h) then R.invocation h else Nothing)
      threadDelay 1000000
      watch (if published then Just current else Nothing)
    owns e = E.entryLease e == Just (E.leaseId lease) && registeredKey e == Just ownKey

unchanged :: Text -> Maybe E.Entry -> E.Compare
unchanged key = maybe (E.Missing key) (E.Modified key . E.entryRevision)

registeredKey :: E.Entry -> Maybe PublicKey
registeredKey e = decodeStrict' (E.entryValue e) >>= parseMaybe (withObject "registration" (.: "publicKey"))

localReport :: (String -> IO (Maybe Unit.UnitState)) -> Mode -> String -> PublicKey -> IO (R.Report, Bool)
localReport query mode name key = do
  unit <- query name
  let inv = unit >>= Unit.unitInvocation
      unready = R.Readiness "unready" mempty
  h <- case unit of
    Just u
      | Unit.unitActive u `elem` ["inactive", "failed", "deactivating"] || not (Unit.unitNetworkReady u) -> pure unready
      | Unit.unitRunning u,
        Just i <- inv -> case mode of
          Systemd -> pure R.ready
          Checked -> do
            observation <- Health.readReadiness name i
            pure $ case observation of
              Just v -> R.Readiness (if Health.ready v then "ready" else "unready") (Health.checks v)
              Nothing -> R.unknown
    _ -> pure R.unknown
  pure (R.Report key inv h, maybe False Unit.unitIdle unit)

-- A holder withdraws its local lease files before removing its keys in etcd.
-- The campaign itself performs that ordered withdrawal. Only a previously
-- serving invocation can be marked draining by a restart turn.
permitsLease :: (Etcd :> es, Concurrent :> es, IOE :> es) => J.Attempt -> TVar (Maybe Text) -> Eff es Bool
permitsLease a usable = do
  inv <- readTVarIO usable
  case inv of
    Nothing -> pure False
    Just i -> do
      (_, old) <- readSnapshot (E.point (R.restartKey (J.meshPrefix a) (J.serviceId a)))
      let turn = old >>= \e -> decodeStrict' (E.entryValue e) >>= parseMaybe R.parseDrain
          matches t = R.instanceId t == J.instanceId a && R.publicKey t == J.publicKey a && R.oldInvocation t == i
      pure (not (any matches turn))
