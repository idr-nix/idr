module Access (Groups, Permissions, groups, apply) where

import Api (Api, get, json, pages, post)
import Control.Monad (forM_, unless, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

newtype Groups = Groups (Map Text (Maybe Text))

instance FromJSON Groups where
  parseJSON value = Groups <$> (parseJSON value >>= traverse (.:? "description"))

data Principal = User Text | Group Text deriving (Eq, Ord)

newtype Permissions = Permissions (Map Principal (Set Text))

instance FromJSON Permissions where
  parseJSON = withObject "project permissions" $ \o -> do
    users <- Map.mapKeys User <$> o .: "users"
    teams <- Map.mapKeys Group <$> o .: "groups"
    pure (Permissions (users <> teams))

inventory :: Api -> Text -> [(Text, Text)] -> Text -> Key -> (Object -> Parser a) -> IO (Map Text a)
inventory api path params field key parse = do
  rows <- pages api path params field
  let entry o = (,) <$> o .: key <*> parse o
  entries <- either fail pure (parseEither (traverse entry) rows)
  let byName = Map.fromList entries
  unless (Map.size byName == length entries) $ fail ("Duplicate entry at " <> T.unpack path)
  pure byName

groups :: Api -> Groups -> IO ()
groups api (Groups wanted) = unless (Map.null wanted) $ do
  let path = "/api/v2/authorizations/groups"
  current <- inventory api path [] "groups" "name" $ \o -> (,) <$> o .: "id" <*> o .:? "description"
  forM_ (Map.toList wanted) $ \(name, description) -> case Map.lookup name current of
    Nothing -> json api "POST" path (object ["name" .= name, "description" .= description])
    Just (uuid, old) -> forM_ description $ \value ->
      when (old /= Just value) $
        json api "PATCH" (path <> "/" <> uuid) (object ["description" .= value])

apply :: Api -> Bool -> Text -> Text -> Permissions -> IO ()
apply api strict project visibility (Permissions wanted) = do
  -- The same endpoints operate on global permissions without a project key.
  when (T.null (T.strip project)) $ fail "SonarQube project permissions need a project key"
  let scope = [("projectKey", project)]
      grants field key constructor names
        | strict || not (null names) =
            Map.mapKeys constructor <$> inventory api ("/api/permissions/" <> field) scope field key (.: "permissions")
        | otherwise = pure Map.empty
  users <- grants "users" "login" User [login | User login <- Map.keys wanted]
  teams <- grants "groups" "name" Group [name | Group name <- Map.keys wanted]
  let live = users <> teams
      managed = if strict then live else Map.intersection live wanted
      changes before after =
        [ (who, permission)
        | (who, existing) <- Map.toList before,
          permission <- Set.toList (existing `Set.difference` Map.findWithDefault Set.empty who after),
          visibility /= "public" || permission `notElem` ["user", "codeviewer"]
        ]
      revoke = changes managed wanted
      change operation (who, permission) = do
        let (kind, principal) = case who of
              User login -> ("user", ("login", login))
              Group name -> ("group", ("groupName", name))
        post api ("/api/permissions/" <> operation <> "_" <> kind) (principal : ("permission", permission) : scope)
  -- SonarQube rejects removing the caller's own direct admin grant.
  protected <- case [login | (User login, "admin") <- revoke] of
    [] -> pure []
    _ -> do
      me <- get api "/api/users/current" []
      login <- either fail pure (parseEither (.: "login") me)
      pure [(User login, "admin")]
  forM_ (filter (`notElem` protected) revoke) (change "remove")
  forM_ (changes wanted managed) (change "add")
