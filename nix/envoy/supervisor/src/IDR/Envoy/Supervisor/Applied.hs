-- Whether Envoy has applied the installed resources.
module IDR.Envoy.Supervisor.Applied
  ( Resources (..),
    everything,
    baseline,
    applied,
    Response (..),
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, when)
import Data.Aeson (FromJSON (..), Value, withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Scientific (Scientific)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (trySync)
import IDR.Envoy.Supervisor.Admin
import IDR.Envoy.Supervisor.Runtime
import System.Directory (doesPathExist)
import System.FilePath (takeFileName, (</>))

-- A kind of dynamic resources, each installed as files that Envoy watches.
data Resources = Listeners | Clusters | Routes | Secrets deriving (Eq)

everything :: [Resources]
everything = [Listeners, Clusters, Routes, Secrets]

-- A discovery response, as installed.
data Response = Response {version :: Text, resources :: [Value]}

instance FromJSON Response where
  parseJSON = withObject "discovery response" $ \o -> Response <$> o .: "version_info" <*> o .: "resources"

newtype Named = Named Text

instance FromJSON Named where
  parseJSON = withObject "resource" $ \o -> Named <$> o .: "name"

-- The statistics before installing, read again while the admin interface is
-- briefly unavailable.
baseline :: Runtime -> IO Statistics
baseline run = do
  deadline <- (+ 10) <$> now
  let attempt = do
        stats <- trySync (statistics run)
        case stats of
          Right found -> pure found
          Left _ -> do
            time <- now
            when (time > deadline) $ fail "Envoy's admin interface does not answer, so nothing was installed"
            threadDelay 200000
            attempt
  attempt

-- A resource name as Envoy's statistics spell it.
statName :: Text -> Text
statName = T.replace ":" "_" . T.replace ":/" "_" . T.replace "://" "_"

-- A subscription to installed files: the statistics that Envoy keeps for it,
-- and the version it should reach.
data Subscription = Subscription {label :: Text, of' :: Resources, prefixes :: [Text], wanted :: Text}

-- The subscriptions to the installed files of the given kinds. A route table
-- or secret that no resource uses has no statistics, nor does one that the
-- generation being installed, if given, removes: Envoy may have refused it.
subscriptions :: Runtime -> [Resources] -> Statistics -> Maybe FilePath -> IO [Subscription]
subscriptions (Runtime run) kinds stats generation =
  concat
    <$> sequence
      [ single Listeners "listeners" "listener_manager.lds" ("listeners" </> "lds.json"),
        single Clusters "clusters" "cluster_manager.cds" ("clusters" </> "cds.json"),
        named Routes "routes" "route.json" "route table" $ \name ->
          [fromMaybe stat (T.stripSuffix ".version_text" stat) | stat <- names, (".rds." <> name <> ".version_text") `T.isSuffixOf` stat],
        named Secrets "secrets" "secret.json" "secret" $ \name ->
          ["sds." <> name | ("sds." <> name <> ".version_text") `elem` names]
      ]
  where
    xds = run </> "xds"
    names = Map.keys stats
    single kind shown prefix file
      | kind `elem` kinds = do
          response <- decodeFile (xds </> file)
          pure [Subscription shown kind [prefix] (version response)]
      | otherwise = pure []
    named kind directory file shown found
      | kind `elem` kinds = do
          -- Directories of removed resources stay, without their file.
          installed <- files (xds </> directory) >>= filterM (\resource -> doesPathExist (resource </> file))
          kept <- flip filterM installed $ \resource -> case generation of
            Nothing -> pure True
            Just new -> doesPathExist (new </> "xds" </> directory </> takeFileName resource)
          mapM (subscription kind file shown found) kept
      | otherwise = pure []
    subscription kind file shown found resource = do
      response <- decodeFile (resource </> file)
      Named name <- case resources response of
        first : _ -> either fail pure (parseNamed first)
        [] -> fail (resource </> file ++ " holds no resource")
      pure (Subscription (shown <> " " <> name) kind (found (statName name)) (version response))
    parseNamed = parseEither parseJSON

-- Waits until Envoy has applied the installed resources of the given kinds,
-- and its new listeners and clusters are ready, or fails with what it has not
-- applied or refused. A running Envoy's refusals count from the statistics
-- read before installing, and only where Envoy itself still shows them: a
-- draining Envoy's refusals add to the new one's statistics. A new Envoy's
-- count from its start, as its configuration dump shows them.
applied :: Runtime -> [Resources] -> Maybe Statistics -> Maybe FilePath -> IO ()
applied run kinds before generation = do
  seconds <- applyTimeout
  deadline <- (+ fromIntegral seconds) <$> now
  let attempt = do
        state <- trySync look
        let (refused, pending) = either (const ([], ["Envoy's admin interface does not answer"])) id state
        when (refused /= []) $ fail ("Envoy refused: " ++ T.unpack (T.intercalate "; " (nub refused)))
        when (pending /= []) $ do
          time <- now
          when (time > deadline) $ fail ("Envoy has not applied: " ++ T.unpack (T.intercalate "; " pending))
          threadDelay 200000
          attempt
  attempt
  where
    look = do
      stats <- statistics run
      subscribed <- subscriptions run kinds stats generation
      let text name = either Just (const Nothing) =<< Map.lookup name stats
          number from name = maybe 0 (either (const 0) id) (Map.lookup name from) :: Scientific
          behind subscription = any (\prefix -> text (prefix <> ".version_text") /= Just (wanted subscription)) (prefixes subscription)
          pending =
            [label subscription | subscription <- subscribed, behind subscription]
              ++ ["warming clusters" | Clusters `elem` kinds, number stats "cluster_manager.warming_clusters" > 0]
              ++ ["warming listeners" | Listeners `elem` kinds, number stats "listener_manager.total_listeners_warming" > 0]
      refused <- case before of
        Nothing -> do
          Reasons listeners' clusters' <- reasons run
          pure (listeners' ++ clusters')
        Just earlier -> do
          let grown name = number stats name > number earlier name
              rejected = [subscription | subscription <- subscribed, any (\prefix -> grown (prefix <> ".update_rejected")) (prefixes subscription)]
              failed = Listeners `elem` kinds && grown "listener_manager.listener_create_failure"
          Reasons listeners' clusters' <- if null rejected && not failed then pure (Reasons [] []) else reasons run
          let shown kind = case kind of
                Listeners -> listeners'
                Clusters -> clusters'
                _ -> []
              -- Each kind's refusal shows in that kind's own error states.
              local = [subscription | subscription <- rejected, label subscription `elem` pending || shown (of' subscription) /= []]
              labels = map label local
              refusing = nub (map of' local ++ [Listeners | failed])
          pure $
            if null local && not failed
              then []
              else labels ++ ["listeners" | failed, "listeners" `notElem` labels] ++ concatMap shown refusing
      pure (refused, pending)
