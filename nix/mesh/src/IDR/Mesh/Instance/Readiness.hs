{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

-- A readiness key has the lifetime of its registration. All comparisons
-- belong to one etcd transaction and no application credentials leave the
-- machine.
module IDR.Mesh.Instance.Readiness
  ( Mode (..),
    identify,
    metadata,
    observe,
    permitsLease,
  )
where

import Control.Concurrent.STM (TVar, writeTVar)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text (Text)
import Effectful
import Effectful.Concurrent (Concurrent, threadDelay)
import Effectful.Concurrent.STM (atomically, readTVarIO)
import IDR.Common.Readiness qualified as Health
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Effect (Etcd, readSnapshot, transaction)
import IDR.Mesh.Identity qualified as I
import IDR.Mesh.Instance.Journal qualified as J
import IDR.Mesh.PublicKey (PublicKey)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.UnitState qualified as Unit

data Mode = Unchecked | Checked

identify :: Bool -> Mode
identify checked = if checked then Checked else Unchecked

metadata :: Mode -> [Pair]
metadata Unchecked = []
metadata Checked = ["healthChecked" .= True]

type Monitoring es = (Etcd :> es, Concurrent :> es, IOE :> es)

-- Polling includes the freshness deadline. Only changes to the result are
-- published, so a probe heartbeat does not wake every consumer in the mesh.
observe :: (Monitoring es) => String -> J.Attempt -> E.Lease -> Mode -> TVar (Maybe Text) -> Eff es ()
observe unit attempt lease mode usable = case mode of
  Unchecked -> pure ()
  Checked -> watch Nothing
  where
    ownKey = J.publicKey attempt
    ownId = J.instanceId attempt
    prefix = J.meshPrefix attempt
    service = J.serviceId attempt
    ownRegistration = I.instanceKey prefix service ownId
    usableAs = atomically . writeTVar usable
    watch previous = do
      h <- liftIO (localReport unit ownKey)
      let key = R.healthKey prefix service ownId
          contents = BL.toStrict (encode h)
      published <-
        if previous == Just h
          then pure True
          else do
            (_, (reg, old)) <- readSnapshot ((,) <$> E.point ownRegistration <*> E.point key)
            case reg of
              Just e | owns e -> do
                result <- transaction [E.Modified ownRegistration (E.entryRevision e), unchanged key old] [E.Put key contents (Just (E.leaseId lease))]
                pure (isJust result)
              _ -> pure False
      usableAs (if published && R.eligible (R.readiness h) then R.invocation h else Nothing)
      threadDelay 1000000
      watch (if published then Just h else Nothing)
    owns e = E.entryLease e == Just (E.leaseId lease) && registeredKey e == Just ownKey

unchanged :: Text -> Maybe E.Entry -> E.Compare
unchanged key = maybe (E.Missing key) (E.Modified key . E.entryRevision)

registeredKey :: E.Entry -> Maybe PublicKey
registeredKey e = decodeStrict' (E.entryValue e) >>= parseMaybe (withObject "registration" (.: "publicKey"))

localReport :: String -> PublicKey -> IO R.Report
localReport name key = do
  unit <- Unit.unitState name
  let inv = unit >>= Unit.unitInvocation
  observation <- case unit of
    Just u | Unit.unitRunning u, Just i <- inv -> Health.readReadiness name i
    _ -> pure Nothing
  let h = case observation of
        Just v -> R.Readiness (if Health.ready v then "ready" else "unready") (Health.checks v)
        Nothing -> R.unknown
  pure (R.Report key inv h)

-- A holder withdraws its local lease files before removing its keys in etcd.
-- The campaign itself performs that ordered withdrawal. Only a previously
-- serving invocation can be marked draining by a restart turn.
permitsLease :: (Etcd :> es, Concurrent :> es, IOE :> es) => Mode -> J.Attempt -> TVar (Maybe Text) -> Eff es Bool
permitsLease Unchecked _ _ = pure True
permitsLease Checked a usable = do
  inv <- readTVarIO usable
  case inv of
    Nothing -> pure False
    Just i -> do
      (_, old) <- readSnapshot (E.point (R.restartKey (J.meshPrefix a) (J.serviceId a)))
      let turn = old >>= \e -> decodeStrict' (E.entryValue e) >>= parseMaybe R.parseDrain
          matches t = R.instanceId t == J.instanceId a && R.publicKey t == J.publicKey a && R.oldInvocation t == i
      pure (not (any matches turn))
