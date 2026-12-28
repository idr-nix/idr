{-# LANGUAGE DeriveAnyClass #-}

module Policies (Declaration, apply) where

import Api qualified
import Control.Monad (forM, forM_, unless, when, zipWithM_)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (Pair, Parser, parseEither)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import GHC.Generics (Generic)
import IDR.Common.Log (describe, trySync)

data Action = Action Text (Map Text Text) deriving (Eq, Ord)

instance FromJSON Action where
  parseJSON = withObject "destination" $ \o -> Action <$> o .: "type" <*> o .: "args"

instance ToJSON Action where
  toJSON (Action kind args) = object ["type" .= kind, "args" .= args]

data Step = Step
  { delayMinutes :: Int,
    multiAck :: Bool,
    userIDs :: [Text],
    schedules :: [Text],
    rotations :: [Text],
    actions :: [Action]
  }
  deriving (Generic, FromJSON)

data Policy = Policy
  { description :: Maybe Text,
    repeat :: Maybe Int,
    steps :: Maybe [Step]
  }
  deriving (Generic, FromJSON)

data Service = Service
  { description :: Maybe Text,
    escalationPolicy :: Text
  }
  deriving (Generic, FromJSON)

data Declaration = Declaration
  { escalationPolicies :: Map Text Policy,
    services :: Map Text Service
  }
  deriving (Generic, FromJSON)

type Inventory = Map Text [Object]

-- Advance each connection independently. An incomplete page cannot establish
-- that a name is free, and a repeated cursor must not trap a reconciliation.
inventory :: Api.Api -> Declaration -> IO Inventory
inventory api desired = collect Map.empty (Map.fromList [(table, "") | (table, _, True) <- fields]) Set.empty
  where
    policies = Map.elems desired.escalationPolicies
    steps = concat [ss | Just ss <- map (.steps) policies]
    fields =
      [ ("services", "serviceCursor", not (Map.null desired.services)),
        ("policies", "policyCursor", not (null policies && Map.null desired.services)),
        ("rotations", "rotationCursor", any (not . null . (.rotations)) steps),
        ("schedules", "scheduleCursor", any (not . null . (.schedules)) steps)
      ]
    collect acc cursors seen
      | Map.null cursors = pure acc
      | otherwise = do
          let args (table, cursor, _) = [Key.fromText table .= Map.member table cursors, cursor .= Map.findWithDefault ("" :: Text) table cursors]
          -- GoAlert budgets 100 downstream calls per query. Each policy and
          -- each of its up to ten steps by default costs a call.
          let withSteps = any (isJust . (.steps)) policies
              pageSize = if withSteps then 8 else 100 :: Int
          result <- Api.inventory api (object (["steps" .= withSteps, "pageSize" .= pageSize] ++ concatMap args fields))
          pages <- Map.traverseWithKey (\table _ -> parse (readPage table) result) cursors
          let next = Map.mapMaybe snd pages
              advanced = Set.fromList (Map.toList next)
          unless (Set.disjoint seen advanced) (fail "GoAlert returned a repeated page")
          collect (Map.unionWith (++) (Map.map fst pages) acc) next (Set.union seen advanced)
    readPage table result = do
      connection <- result .: Key.fromText (if table == "policies" then "escalationPolicies" else table)
      nodes <- connection .: "nodes"
      page <- connection .: "pageInfo"
      more <- page .: "hasNextPage"
      next <- if more then Just <$> page .: "endCursor" else pure Nothing
      when (more && (next == Just "" || null nodes)) (fail "Missing page")
      pure (nodes, next)

-- Parsing failures must not include server responses or webhook URLs.
parse :: (a -> Parser b) -> a -> IO b
parse parser = either (const $ fail "Incomplete GoAlert response") pure . parseEither parser

data Index = Index
  { schedules :: Map Text [Text],
    rotations :: Map Text [Text]
  }

resolve :: Map Text [Text] -> Text -> Text -> [Text] -> IO [Action]
resolve index kind field = mapM $ \name ->
  case Map.lookup (Text.toLower name) index of
    Just [ident] -> pure (Action ("builtin-" <> kind) (Map.singleton field ident))
    _ -> fail ("Missing or ambiguous GoAlert " <> Text.unpack kind <> " " <> Text.unpack name)

stepInput :: Index -> Step -> IO [Pair]
stepInput index step = do
  let users = map (Action "builtin-user" . Map.singleton "user_id") step.userIDs
  rotations <- resolve index.rotations "rotation" "rotation_id" step.rotations
  schedules <- resolve index.schedules "schedule" "schedule_id" step.schedules
  let actions = Set.fromList (users ++ rotations ++ schedules ++ step.actions)
  pure ["delayMinutes" .= step.delayMinutes, "multiAck" .= step.multiAck, "actions" .= actions]

optional :: (ToJSON a) => Key -> Maybe a -> [Pair]
optional key = maybe [] (\x -> [key .= x])

type Write = Text -> Value -> IO Object

create :: Write -> Text -> Key -> [Pair] -> IO Text
create write op key fields = write op (object fields) >>= parse (\o -> o .: key >>= (.: "id"))

update :: Write -> Text -> Key -> [Pair] -> IO ()
update write op key fields = do
  ok <- write op (object fields) >>= parse (.: key)
  unless ok (fail ("GoAlert rejected " <> Text.unpack op))

diff :: (FromJSON a, Eq a, ToJSON a) => Object -> Key -> Maybe a -> Parser [Pair]
diff stored key (Just value) = do
  old <- stored .: key
  pure [key .= value | old /= value]
diff _ _ Nothing = pure []

reconcilePolicy :: Write -> Index -> Map Text Object -> Text -> Policy -> IO Text
reconcilePolicy write index existing name desired = do
  requested <- traverse (mapM (stepInput index)) desired.steps
  case Map.lookup (Text.toLower name) existing of
    Nothing ->
      create write "CreatePolicy" "createEscalationPolicy" $
        ["name" .= name] ++ optional "description" desired.description ++ optional "repeat" desired.repeat ++ optional "steps" (map object <$> requested)
    Just current -> do
      (ident, changed) <- parse (\o -> (,) <$> o .: "id" <*> ((++) <$> diff o "description" desired.description <*> diff o "repeat" desired.repeat)) current
      shorter <- case requested of
        Nothing -> pure []
        Just wanted -> do
          old <- parse (\o -> o .: "steps" >>= mapM parseStep) current
          zipWithM_ updateStep old wanted
          forM_ (drop (length old) wanted) $ \fields -> do
            _ <- create write "AddStep" "createEscalationPolicyStep" (("escalationPolicyID" .= ident) : fields)
            pure ()
          -- GoAlert's order update removes steps missing from stepIDs.
          pure ["stepIDs" .= map fst (take (length wanted) old) | length old > length wanted]
      unless (null (changed ++ shorter)) $
        update write "UpdatePolicy" "updateEscalationPolicy" (("id" .= ident) : changed ++ shorter)
      pure ident
  where
    parseStep o = do
      ident <- o .: "id" :: Parser Text
      delay <- o .: "delayMinutes" :: Parser Int
      multi <- o .: "multiAck" :: Parser Bool
      actions <- o .: "actions" :: Parser [Action]
      pure (ident, object ["delayMinutes" .= delay, "multiAck" .= multi, "actions" .= Set.fromList actions])
    updateStep (ident, old) fields =
      unless (old == object fields) $
        update write "UpdateStep" "updateEscalationPolicyStep" (("id" .= ident) : fields)

apply :: Api.Api -> IO () -> Declaration -> IO ()
apply api guardWrite desired = do
  raw <- inventory api desired
  let entries table = Map.findWithDefault [] table raw
      targets table key = parse (fmap (Map.fromListWith (++)) . mapM (\o -> (,) <$> (Text.toLower <$> o .: key) <*> ((: []) <$> o .: "id"))) (entries table)
      named table = do
        namedItems <- parse (mapM (\o -> (,) <$> (Text.toLower <$> o .: "name") <*> pure o)) (entries table)
        let index = Map.fromList namedItems
        unless (Map.size index == length namedItems) (fail "Duplicate names in GoAlert inventory")
        pure index
      write = Api.mutate api guardWrite
  index <- Index <$> targets "schedules" "name" <*> targets "rotations" "name"
  policies <- named "policies"
  services <- named "services"
  let policyIDs = Map.map (parse (.: "id")) policies
  -- An invalid policy must not redirect its services, or prevent changes to
  -- unrelated policies and services.
  results <- Map.traverseWithKey (\name policy -> trySync (reconcilePolicy write index policies name policy)) desired.escalationPolicies
  let available = Map.union (Map.mapKeys Text.toLower (Map.map (either (const $ fail "Unresolved escalation policy") pure) results)) policyIDs
  errors <- forM (Map.toList desired.services) $ \(name, service) -> do
    result <- trySync $ do
      policy <- maybe (fail "Unknown escalation policy") id (Map.lookup (Text.toLower service.escalationPolicy) available)
      case Map.lookup (Text.toLower name) services of
        Nothing -> do
          _ <- create write "CreateService" "createService" (["name" .= name, "escalationPolicyID" .= policy] ++ optional "description" service.description)
          pure ()
        Just existing -> do
          changed <- parse (\o -> (++) <$> diff o "description" service.description <*> diff o "escalationPolicyID" (Just policy)) existing
          unless (null changed) $ do
            ident <- parse (.: "id") existing :: IO Text
            update write "UpdateService" "updateService" (("id" .= ident) : changed)
    pure (either (Just . describe) (const Nothing) result)
  case [describe err | Left err <- Map.elems results] ++ catMaybes errors of
    [] -> pure ()
    first : _ -> fail first
