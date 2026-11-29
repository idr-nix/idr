{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}

-- The agent's side of proposals: root proposes a value of a workload's
-- service by renaming a file to proposals/<name>.json in the workload's
-- shared directory, as {"replaces": <revision or null>, "value": ...}. The
-- agent stores the value if the one it replaces is still current, or if there
-- is none for null, and then removes the proposal.
module IDR.Mesh.Proposals (submitProposals) where

import Control.Concurrent.STM (check, readTVar, writeTVar)
import Control.Concurrent.STM qualified as STM
import Control.Exception (fromException)
import Control.Monad (forever, unless, when)
import Data.Aeson
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Effectful
import Effectful.Concurrent (Concurrent, threadDelay)
import Effectful.Concurrent.STM (atomically, newTVarIO)
import Effectful.Exception (bracket, trySync)
import Effectful.Reader.Static (Reader)
import Foreign.C.Error (Errno (..), eLOOP)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.MeshValue (Proposal (..))
import IDR.Mesh.Common (readOptionalFile, removeIfExists)
import IDR.Mesh.Effects (Log, logFailure, logLine)
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Effect (transaction, withEtcd)
import IDR.Mesh.Instance (Cluster (..), Registrar, clusterOf)
import IDR.Mesh.PeerData
import IDR.Mesh.Sharing (identityDirectory, proposalsDirectory)
import System.Directory (doesDirectoryExist, doesFileExist, renameFile)
import System.FilePath ((<.>), (</>))
import System.INotify (EventVariety (CloseWrite, MoveIn), addWatch, initINotify, killINotify)
import System.IO.Error (isPermissionError, isUserError)

-- Takes each proposal of the workload's shared values by renaming it, submits
-- it, and removes it once etcd has answered. A proposal written meanwhile keeps
-- its name and comes next. While etcd fails, the taken one is tried again every
-- five seconds. One that a previous agent took and did not finish is submitted
-- again. Runs until cancelled.
submitProposals ::
  (Reader Registrar :> es, Log :> es, Concurrent :> es, IOE :> es) =>
  String ->
  MeshPrefix ->
  ServiceId ->
  [Text] ->
  Eff es ()
submitProposals name mesh own shares
  | null shares = pure ()
  | otherwise = bracket (liftIO initINotify) (liftIO . killINotify) $ \inotify -> do
      let directory = proposalsDirectory (identityDirectory name mesh own)
      -- netd creates the directory once the workload starts, or once it
      -- receives the workload's values.
      waitForDirectory directory
      pending <- newTVarIO True
      let wake = STM.atomically (writeTVar pending True)
      _ <- liftIO (addWatch inotify [MoveIn, CloseWrite] (BC.pack directory) (const wake))
      forever $ do
        atomically (readTVar pending >>= check >> writeTVar pending False)
        retries <- traverse (submit directory) shares
        when (or retries) $ threadDelay 5000000 >> liftIO wake
  where
    waitForDirectory directory = do
      present <- liftIO (doesDirectoryExist directory)
      unless present $ threadDelay 5000000 >> waitForDirectory directory
    -- Returns whether to try again.
    submit directory value = do
      let proposal = directory </> T.unpack value <.> "json"
          taken = directory </> T.unpack value <.> "taken"
      -- A taken proposal is finished first; one waiting then comes next.
      let finish = liftIO (removeIfExists taken >> doesFileExist proposal)
      found <- trySync . liftIO $ do
        claimed <- doesFileExist taken
        waiting <- doesFileExist proposal
        when (waiting && not claimed) $ renameFile proposal taken
        readOptionalFile taken
      case found of
        -- One that only root can read, a symbolic link or no regular file
        -- stays unreadable. Other errors, such as too many open files, pass.
        Left err
          | maybe False unreadable (fromException err) -> do
              logFailure (name ++ ": ignored an unreadable proposal for " ++ T.unpack value) err
              either (const False) id <$> trySync finish
          | otherwise -> do
              logFailure (name ++ ": could not read the proposal for " ++ T.unpack value) err
              pure True
        Right Nothing -> pure False
        Right (Just bytes) -> case eitherDecodeStrict' bytes of
          Left reason -> do
            logLine (name ++ ": ignored the proposal for " ++ T.unpack value ++ ": " ++ reason)
            finish
          Right proposal' -> do
            result <- trySync (store value proposal')
            case result of
              Right stored -> do
                logLine (name ++ ": " ++ (if stored then "stored" else "outdated") ++ " proposal for " ++ T.unpack value)
                finish
              Left err -> do
                logFailure (name ++ ": could not store the proposal for " ++ T.unpack value) err
                pure True
    unreadable e = isPermissionError e || isUserError e || ioe_errno e == Just loop
    Errno loop = eLOOP
    store value proposal' = do
      Cluster {server} <- clusterOf mesh
      let key = sharedKey mesh own value
          condition = maybe (E.Missing key) (E.Modified key) (replaces proposal')
          change = E.Put key (BL.toStrict (encode (proposed proposal'))) Nothing
      written <- withEtcd (E.withMeshEtcd server) (transaction [condition] [change])
      pure (written /= Nothing)
