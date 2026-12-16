{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- The part of a deployment that waits: for the declaration to arrive, for its
-- approval, and for those changes that the bindings wait for. Deploying an
-- unchanged declaration retries what had failed.
module Deployment (await) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.IORef
import Data.List (find, nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Election (held)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Kubernetes.Client (Body (..), Client, list, request)
import Objects hiding (request)
import Settings

data Progress
  = Finished
  | Pending Text
  | -- | Goes on without this deployment.
    Background Text
  | Broken Text
  deriving (Eq)

await :: Settings -> Client -> IO ()
await settings client = do
  token <- T.take 16 . digest . (,) settings.declaration.id <$> getCurrentTime
  asked <- newIORef Nothing
  let loop said = do
        result <- trySync (observeOnce asked token)
        let states = either (\e -> [("", Pending (T.pack (describe e)))]) Prelude.id result
            say = nub [line name why | (name, s) <- states, Just why <- [reasonOf s]]
        unless (say == said) (mapM_ logLine say)
        unless (null [() | (_, Broken _) <- states]) $
          fail "The mesh bindings need attention. Repeat the deployment to retry"
        -- Each deployment can retry a failed rotation. Only the active
        -- replica waits for machines that may deploy later in the same run.
        unless (null [() | (_, Pending _) <- states]) $ do
          active <- held
          if active
            then threadDelay 2_000_000 >> loop say
            else logLine "Only the active replica waits for pending mesh bindings"
      deadline = do
        threadDelay (settings.timeout * 1_000_000)
        logLine "Timed out waiting for mesh bindings. Pending changes continue in the background"
  -- Bound even a slow list or a batch of retries, before systemd gives up.
  race_ deadline (loop [])
  where
    line name why = T.unpack (if T.null name then why else name <> ": " <> why)
    reasonOf s = case s of
      Finished -> Nothing
      Pending why -> Just why
      Background why -> Just (continuing why)
      Broken why -> Just why
    continuing why = why <> ". This continues in the background"
    base = "/apis/idr.io/v1/"
    wanted = settings.declaration
    observeOnce asked token = do
      (_, ts) <- list client (base <> "podmeshtemplates") []
      (_, bs) <- list client (base <> "podmeshbindings") []
      let missing kind names vs = [(n, Pending ("Waiting for bootstrap to apply this " <> kind)) | n <- names, isNothing (find (\v -> meta v "name" == n && annotation v declarationKey == wanted.id) vs)]
          absent = missing "template" wanted.templates ts ++ missing "binding" wanted.bindings bs
          known = [either (const Nothing) Just (binding v) | v <- bs]
          declared = [b | Just b <- known, b.declaration /= ""]
      if not (null absent)
        then pure absent
        else do
          -- What had failed before starts over once. The controller notes the
          -- tokens that it saw with each later failure, which is final here.
          before <- readIORef asked
          names <- maybe (mapM (\b -> b.name <$ retry' token b) [b | b <- declared, b.name `elem` wanted.bindings, not (null (failuresOf b))]) pure before
          writeIORef asked (Just names)
          pure (map (\b -> (b.name, progress (if b.name `elem` names then Just token else Nothing) b)) declared)
    retry' token b = do
      (code, _) <- request client "PATCH" (base <> "podmeshbindings/" <> b.name) [] (MergePatch (object ["metadata" .= object ["annotations" .= object [Key.fromText retryKey .= (wanted.id <> " " <> token)]]]))
      unless (code == 200) (fail ("Cannot retry the rotation of " ++ T.unpack b.name ++ ": HTTP " ++ show code))
    failuresOf b = [f | Just f <- map (.failure) (Map.elems (rotationsOf b.status))]

    progress token b
      | b.deleting,
        Just c <- condition "Settled" b,
        c.status /= "True" =
          waitFor b "Withdrawing the Pods of this binding." (explain "Settled" b)
      | b.deleting || b.name `notElem` wanted.bindings = waitFor b "Withdrawing the Pods of this binding" ""
      | b.status.observedGeneration /= Just b.generation || b.status.declaration /= Just wanted.id = Pending (if approvedAs b == "Unknown" then explain "Approved" b else "Waiting for the binding controller")
      -- The binding that has the service may leave with this declaration.
      | fmap (.reason) (condition "Approved" b) == Just "ServiceInUse" = Pending (explain "Approved" b)
      | approvedAs b /= "True" = Broken (explain "Approved" b)
      | fmap (.status) (condition "Settled" b) == Just "True" = Finished
      | f : _ <- failuresOf b = if maybe True (`T.isInfixOf` f.retry) token then Broken (explain "Settled" b) else Pending "Retrying"
      | fmap (.reason) (condition "Settled" b) == Just "ReplacementRefused" = if background b then Background (explain "Settled" b) else Broken (explain "Settled" b)
      | otherwise = waitFor b (explain "Settled" b) ""
    waitFor b what detail = (if background b then Background else Pending) (T.strip (what <> " " <> detail))
    background b = maybe False (not . (.synchronous)) b.status.change
    condition kind b = find ((== kind) . (.kind)) (fromMaybe [] b.status.conditions)
    approvedAs b = maybe "" (.status) (condition "Approved" b)
    explain kind b = maybe "Waiting for the binding controller" (\c -> T.strip (c.reason <> " " <> c.message)) (condition kind b)
