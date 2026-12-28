module Projects (Declaration, apply) where

import Access qualified
import Api (Api, get, pages, post)
import Control.Monad (forM_, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.Foldable (traverse_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import IDR.Common.Log (describe, trySync)

data Project = Project
  { name :: Text,
    mainBranch :: Maybe Text,
    visibility :: Maybe Text,
    qualityGate :: Maybe Text,
    permissions :: Maybe Access.Permissions
  }

data Condition = Condition {metric :: Text, op :: Text, threshold :: Text}

data Declaration = Declaration
  { projects :: Map Text Project,
    qualityGates :: Map Text [Condition],
    groups :: Access.Groups,
    strict :: Bool
  }

instance FromJSON Project where
  parseJSON = withObject "project" $ \o ->
    Project <$> o .: "name" <*> o .:? "mainBranch" <*> o .:? "visibility" <*> o .:? "qualityGate" <*> o .:? "permissions"

instance FromJSON Condition where
  parseJSON = withObject "condition" $ \o ->
    Condition <$> o .: "metric" <*> o .: "op" <*> o .: "error"

instance FromJSON Declaration where
  parseJSON = withObject "declaration" $ \o -> do
    projects <- o .: "projects"
    when (Map.member "" projects) $ fail "Missing SonarQube project key"
    declarations <- o .: "qualityGates" >>= traverse (.: "conditions")
    Declaration projects declarations <$> o .: "groups" <*> o .: "strict"

-- The project filter is a comma-separated query string. Bound its length
-- even when each key contains characters requiring URL encoding.
batches :: [Text] -> [Text]
batches [] = []
batches keys = Text.intercalate "," batch : batches rest
  where
    size = length $ takeWhile (<= 2000) $ drop 1 $ scanl (\n k -> n + 1 + Text.length k) 0 keys
    (batch, rest) = splitAt (max 1 size) keys

inventory :: Api -> [Text] -> IO (Map Text Text)
inventory api keys = do
  let fetch batch = pages api "/api/projects/search" [("projectKeys", batch)] "components"
  components <- concat <$> traverse fetch (batches keys)
  entries <- either fail pure $ parseEither (mapM (\o -> (,) <$> o .: "key" <*> o .: "visibility")) components
  let actual = Map.fromList entries
  unless (length entries == Map.size actual && Map.keysSet actual `Set.isSubsetOf` Set.fromList keys) $
    fail "SonarQube returned duplicate or differently cased project keys"
  pure actual

reconcileProject :: Api -> Map Text Text -> Bool -> (Text, Project) -> IO ()
reconcileProject api existing strict (key, project) = do
  let current = Map.lookup key existing
      visibility = fromMaybe (fromMaybe "private" current) project.visibility
  case current of
    Nothing ->
      post api "/api/projects/create" $
        [("project", key), ("name", project.name), ("visibility", visibility)]
          ++ [("mainBranch", branch) | Just branch <- [project.mainBranch]]
    Just old ->
      when (old /= visibility) $
        post api "/api/projects/update_visibility" [("project", key), ("visibility", visibility)]
  traverse_ (Access.apply api strict key visibility) project.permissions

gate :: Api -> Set.Set Text -> (Text, [Condition]) -> IO ()
gate api present (name, wanted) = do
  unless (Set.member name present) $ post api "/api/qualitygates/create" [("name", name)]
  unless (null wanted) $ do
    -- A newly created gate already contains SonarQube's default conditions.
    details <- get api "/api/qualitygates/show" [("name", name)]
    let parse o = do
          conditions <- o .: "conditions"
          byMetric <- mapM (\c -> (,) <$> c .: "metric" <*> ((,,) <$> c .: "id" <*> c .: "op" <*> c .: "error")) conditions
          pure $ Map.fromList byMetric
    current <- either fail pure $ parseEither parse details
    forM_ wanted $ \condition -> do
      let params = [("metric", condition.metric), ("op", condition.op), ("error", condition.threshold)]
      case Map.lookup condition.metric current of
        Nothing -> post api "/api/qualitygates/create_condition" (("gateName", name) : params)
        Just (key, op, threshold) ->
          when (op /= condition.op || threshold /= condition.threshold) $
            post api "/api/qualitygates/update_condition" (("id", key) : params)

assign :: Api -> (Text, [Text]) -> IO ()
assign api (name, keys) = do
  results <- pages api "/api/qualitygates/search" [("gateName", name), ("selected", "selected")] "results"
  selected <- Set.fromList <$> either fail pure (parseEither (mapM (.: "key")) results)
  independent [select key | key <- keys, Set.notMember key selected]
  where
    select key = do
      -- Search only lists browsable projects and explicit associations.
      details <- get api "/api/qualitygates/get_by_project" [("project", key)]
      let readGate o = o .: "qualityGate" >>= \g -> (,) <$> g .: "name" <*> g .: "default"
      (current, inherited) <- either fail pure $ parseEither readGate details
      when (inherited || current /= name) $
        post api "/api/qualitygates/select" [("gateName", name), ("projectKey", key)]

gates :: Api -> Declaration -> IO ()
gates api desired = do
  present <-
    if Map.null desired.qualityGates
      then pure Set.empty
      else do
        response <- get api "/api/qualitygates/list" []
        Set.fromList <$> either fail pure (parseEither (\o -> o .: "qualitygates" >>= mapM (.: "name")) response)
  let assignments = Map.fromListWith (++) [(name, [key]) | (key, p) <- Map.toList desired.projects, Just name <- [p.qualityGate]]
      reconcile name = do
        traverse_ (\conditions -> gate api present (name, conditions)) (Map.lookup name desired.qualityGates)
        traverse_ (\keys -> assign api (name, keys)) (Map.lookup name assignments)
  independent $ map reconcile $ Set.toList (Map.keysSet desired.qualityGates <> Map.keysSet assignments)

-- An invalid gate or missing user in one project must not block other
-- projects' assignments or revocations.
independent :: [IO ()] -> IO ()
independent actions = do
  results <- mapM trySync actions
  let errors = [describe e | Left e <- results]
  unless (null errors) $ fail (unlines errors)

apply :: Api -> Declaration -> IO ()
apply api desired = do
  existing <- inventory api (Map.keys desired.projects)
  independent $
    [Access.groups api desired.groups]
      <> map (reconcileProject api existing desired.strict) (Map.toList desired.projects)
      <> [gates api desired]
