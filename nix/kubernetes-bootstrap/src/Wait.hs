{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Wait for the rollout of Pod isolation that the drain controller carries
-- out. Bootstrap has finished, so workers can enroll meanwhile.
module Wait (awaitRollout) where

import API (observe)
import Control.Concurrent (threadDelay)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Foldable (toList)
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (describe, logLine, trySync)
import Plan
import Reader (Reader, open)
import System.Timeout (timeout)

-- What the controller reported last.
data Report = Report {finished :: Bool, rejected :: [Value], message :: Text}

awaitRollout :: FilePath -> Plan -> Text -> Bool -> Int -> IO ()
awaitRollout config plan level revocation seconds = do
  latest <- newIORef (Report False [] "Waiting for the Kubernetes API")
  reader <- open config
  result <- timeout (seconds * 1000000) $ do
    live <- readObject reader "idr-pod-isolation"
    -- Nothing to wait for on a cluster that never had isolation.
    unless (isolationOf plan == Nothing && live == Nothing) $ do
      started <- getMonotonicTime
      loop reader latest started
  when (result == Nothing) $ do
    report <- readIORef latest
    fail (T.unpack ((if null report.rejected then "Timed out waiting for the rollout of Pod isolation.\n" else rejection) <> report.message))
  where
    isolationOf = fmap (.params) . isolation
    revision = maybe "off" (\p -> text p ["data", "revision"]) (isolationOf plan)
    rejection = "Admission rejects the successors of Pods without an exception. Correct their templates.\n"
    -- The publisher may be correcting a template right now. Its rejected
    -- Pods stay in the report until the new ones are Ready.
    patience = 180
    readObject :: Maybe Reader -> Text -> IO (Maybe Value)
    readObject reader name' =
      trySync (observe config reader (set "metadata" (object ["name" .= String name', "namespace" .= String "kube-system"]) isolationParameters))
        >>= either (\e -> logLine (describe e) >> threadDelay 2000000 >> readObject reader name') pure
    loop reader latest since = do
      found <- readObject reader "idr-pod-isolation-status"
      previous <- readIORef latest
      now <- getMonotonicTime
      let report = judge (found >>= decodeStrict' . T.encodeUtf8 . (`text` ["data", "status"]))
          unchanged = if report.rejected == previous.rejected then since else now
      writeIORef latest report
      when (report.message /= previous.message) (logLine (T.unpack report.message))
      when (not (null report.rejected) && now - unchanged >= patience) (fail (T.unpack (rejection <> report.message)))
      unless report.finished (threadDelay 2000000 >> loop reader latest unchanged)
    judge :: Maybe Value -> Report
    judge = \case
      Just s
        | text s ["revision"] == revision ->
            let count k = case field s k of Number n -> n; _ -> -1
                verified = field s "verified" == Bool True
                enforced = verified && text s ["phase"] `elem` ["enforced", "off"]
                -- Machines deployed later must not hold up this deployment.
                -- A preparing status without this reason may be about to
                -- enforce.
                staged = verified && text s ["phase"] == "preparing" && text s ["reason"] == "AwaitingWorkers" && level == "enforced"
                failed = entries "failed" s
                settled = verified && count "withdrawn" == 0
                refused = [f | revocation && settled, f <- failed, text f ["reason"] == "AdmissionRejected"]
                complete =
                  (level == "prepared" || enforced || staged)
                    && (level /= "migrated" || (count "outstanding" == 0 && null failed))
                    && (not revocation || settled)
                    && null refused
                continuing = ["Pod isolation is enforced once enough workers support it. The rollout continues in the background." | staged && complete]
             in Report complete refused (T.intercalate "\n" (continuing ++ text s ["message"] : [T.unwords [text f ["namespace"] <> "/" <> text f ["pod"], text f ["reason"], text f ["message"]] | k <- ["blocked", "failed"] ++ ["manual" | count "withdrawn" /= 0], f <- take 10 (entries k s)]))
      _ -> Report (level == "prepared" && not revocation) [] "Waiting for the worker drain controller to pick up this policy"
    entries k v = case field v k of
      Array xs -> toList xs
      _ -> []
