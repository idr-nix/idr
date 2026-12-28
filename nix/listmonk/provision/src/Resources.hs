module Resources (Declaration, Change (..), needsLists, needsTemplates, inventory, plan) where

import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)

data Target = Target {existing :: Maybe Int, fields :: Object}

data Declaration = Declaration {lists :: Map Text Target, templates :: Map Text Target}

data Change = Change {path :: String, number :: Maybe Int, body :: Object}

data Row = Row {key :: Int, name :: Text, fields :: Object}

instance FromJSON Row where
  parseJSON = withObject "listmonk record" $ \fields ->
    Row <$> fields .: "id" <*> fields .: "name" <*> pure fields

instance FromJSON Declaration where
  parseJSON = withObject "listmonk declaration" $ \o -> do
    lists <- o .: "lists" >>= Map.traverseWithKey (target normalizeList)
    templates <- o .: "templates" >>= Map.traverseWithKey (target checkTemplate)
    pure Declaration {lists, templates}
    where
      target normalize name fields = do
        when (T.null name || BS.length (encodeUtf8 name) > 2000) $ fail "listmonk names must be between 1 and 2000 bytes"
        existing <- fields .:? "id"
        attrs <- normalize (KM.filter (/= Null) (KM.delete "id" fields))
        pure $ Target existing (KM.insert "name" (String name) attrs)

-- listmonk trims each tag and folds internal whitespace to one hyphen.
normalizeList :: Object -> Parser Object
normalizeList fields =
  fields .:? "tags" >>= \case
    Nothing -> pure fields
    Just tags -> do
      let normalized = map (T.intercalate "-" . filter (not . T.null) . T.split isSpace . T.strip) tags
      when (any (\t -> T.null t || T.length t > 100) normalized) $ fail "Invalid listmonk list tag"
      pure (KM.insert "tags" (toJSON normalized) fields)
  where
    isSpace c = c `elem` [' ', '\t', '\r', '\n', '\f']

checkTemplate :: Object -> Parser Object
checkTemplate fields = do
  body <- fields .: "body"
  when (KM.lookup "type" fields == Just (String "campaign") && not ("{{template\"content\".}}" `T.isInfixOf` T.concat (T.words body))) $
    fail "A listmonk campaign template needs {{ template \"content\" . }}"
  pure fields

needsLists, needsTemplates :: Declaration -> Bool
needsLists = not . Map.null . lists
needsTemplates = not . Map.null . templates

-- The minimal endpoint has no paging. An empty database returns [] in
-- place of the envelope. A restricted reader sees only its assigned lists.
inventory :: Value -> Value -> Parser [Row]
inventory profile result = do
  role <- withObject "API profile" (.: "user_role") profile
  permissions <- role .: "permissions"
  unless (all (`elem` (permissions :: [Text])) ["lists:get_all", "lists:manage_all"]) $
    fail "listmonk provisioning requires global list read and manage permissions"
  case result of
    Array a | null a -> pure []
    _ -> withObject "listmonk list inventory" page result
  where
    page o = do
      rows <- o .: "results"
      total <- o .: "total"
      unless (total == length rows) $ fail "Incomplete listmonk list inventory"
      pure rows

plan :: Declaration -> [Row] -> [Row] -> Parser [Change]
plan desired listsOnServer templatesOnServer =
  (++)
    <$> changes "/lists" list desired.lists listsOnServer
    <*> changes "/templates" template desired.templates templatesOnServer
  where
    list wanted Nothing = pure (KM.insertWith (\_ old -> old) "optin" (String "double") wanted)
    list wanted (Just current) = do
      -- A switch to single opt-in would authorize mail to unconfirmed readers.
      unless (matches (KM.filterWithKey (\key _ -> key == "optin") wanted) current) $
        fail "Cannot change an existing listmonk list's opt-in policy"
      tags <- current .: "tags"
      pure (KM.insertWith (\_ old -> old) "tags" tags wanted)
    template wanted current = do
      case current of
        Just old | KM.lookup "type" old /= KM.lookup "type" wanted -> fail "Cannot change an existing listmonk template's type"
        _ -> pure ()
      pure wanted

matches :: Object -> Object -> Bool
matches desired observed = all (\(k, v) -> KM.lookup k observed == Just v) (KM.toList desired)

changes :: String -> (Object -> Maybe Object -> Parser Object) -> Map Text Target -> [Row] -> Parser [Change]
changes path payload desired rows = do
  unless (Map.size byID == length rows) $ fail ("Duplicate listmonk ID in " <> path)
  selected <- Map.traverseWithKey resolve desired
  let ids = mapMaybe (fmap key) (Map.elems selected)
  unless (Set.size (Set.fromList ids) == length ids) $ fail ("Repeated target ID in " <> path)
  fmap (catMaybes . Map.elems) $ sequence $ Map.intersectionWith update desired selected
  where
    byID = Map.fromList [(r.key, r) | r <- rows]
    byName = Map.fromListWith (++) [(r.name, [r]) | r <- rows]
    resolve name target = case (target.existing, Map.lookup name byName) of
      (Nothing, Nothing) -> pure Nothing
      (Nothing, Just [r]) -> pure (Just r)
      (Just n, _) -> case Map.lookup n byID of
        Nothing -> fail ("Missing declared ID " <> show n <> " in " <> path)
        Just r | r.name == name || not (Map.member name byName) -> pure (Just r)
        _ -> fail ("Rename conflicts with another entry in " <> path)
      _ -> fail ("Ambiguous listmonk name in " <> path <> " (set id explicitly)")
    update target current = do
      let observed = fmap (\r -> r.fields) current
      body <- payload target.fields observed
      pure $ if maybe False (matches target.fields) observed then Nothing else Just (Change path (key <$> current) body)
