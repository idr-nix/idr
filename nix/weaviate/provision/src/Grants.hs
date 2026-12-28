module Grants (Grants, apply) where

import Api (Api, delete, get, post, segment)
import Control.Applicative ((<|>))
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

data Principal = Db Text | Oidc Text | Group Text deriving (Eq, Ord)

type Assignments = Map Principal (Set Text)

data Grants = Grants
  { strict :: Bool,
    roles :: Map Text (Set Value),
    grants :: Assignments
  }

instance FromJSON Grants where
  parseJSON = withObject "declaration" $ \o -> do
    schema <- o .: "permissionSchema"
    let role attrs = Set.fromList <$> (attrs .: "permissions" >>= traverse (permission schema))
    roles <- o .: "roles" >>= traverse role
    grants <- o .: "grants"
    let subjects key constructor = Map.mapKeys constructor <$> grants .: key
    assignments <- Map.unions <$> sequence [subjects "db" Db, subjects "oidc" Oidc, subjects "groups" Group]
    Grants <$> o .: "strict" <*> pure roles <*> pure assignments

-- Weaviate ignores unknown selectors and grants wildcards for omitted ones.
-- Validate names against its OpenAPI fields and compare with the expanded
-- defaults returned by GET, so a more specific live grant still shows drift.
permission :: Object -> Object -> Parser Value
permission schema fields = do
  action <- fields .: "action"
  allowed <- schema .: "action" >>= (.: "enum")
  unless (action `elem` (allowed :: [Text])) $ fail "unknown Weaviate permission action"
  let domain = Key.fromText (T.takeWhileEnd (/= '_') action)
  unless (all (\k -> k == "action" || k == domain) (KM.keys fields)) $
    fail ("unexpected selectors for " <> T.unpack action)
  case KM.lookup domain schema of
    Nothing -> do
      when (KM.member domain fields) $ fail "this action takes no selectors"
      pure (Object fields)
    Just entry -> do
      spec <- withObject "resource" (.: "properties") entry
      raw <- fields .:! domain .!= KM.empty
      unless (all (`KM.member` spec) (KM.keys raw)) $ fail ("unknown selector for " <> T.unpack action)
      let selector k property = do
            def <- property .:? "default"
            value <- maybe (fail "missing permission selector") pure (KM.lookup k raw <|> def)
            values <- property .:? "enum"
            when (T.null value || maybe False (notElem value) (values :: Maybe [Text])) $ fail "invalid permission selector"
            when (k == "groupType" && value /= "oidc") $ fail "only OIDC groups are supported"
            pure $ if k == "collection" || k == "alias" then T.toUpper (T.take 1 value) <> T.drop 1 value else value
      selectors <- KM.traverseWithKey selector spec
      body <-
        if KM.lookup "verbosity" selectors == Just "minimal"
          then do
            when (KM.lookup "collection" selectors /= Just "*") $ fail "a collection selector needs verbose node permissions"
            pure (KM.delete "collection" selectors)
          else pure selectors
      pure (Object (KM.insert domain (toJSON body) fields))

rolePath :: Text -> Text
rolePath name = "/authz/roles/" <> segment name

-- Omitting userType changes both DB and OIDC users with the same name.
subject :: Principal -> (Text, Key, Text)
subject = \case
  Db name -> ("/authz/users/" <> segment name, "userType", "db")
  Oidc name -> ("/authz/users/" <> segment name, "userType", "oidc")
  Group name -> ("/authz/groups/" <> segment name, "groupType", "oidc")

readObjects :: Api -> Text -> (Object -> Parser a) -> IO [a]
readObjects api path item = get api path >>= either fail pure . parseEither (traverse item)

direct :: Api -> Principal -> IO (Set Text)
direct api who = do
  let (path, _, kind) = subject who
  Set.fromList <$> readObjects api (path <> "/roles/" <> kind <> "?includeFullRoles=true") (.: "name")

-- Strict mode needs even principals absent from the declaration, including
-- OIDC users who have never signed in. Only the per-role API lists them all.
inventory :: Api -> Set Text -> IO Assignments
inventory api names = do
  entries <- forM (Set.toList names) $ \name -> do
    users <- readObjects api (rolePath name <> "/user-assignments") $ \entry -> do
      kind <- entry .: "userType"
      user <- entry .: "userId"
      case kind :: Text of
        "db_user" -> pure (Db user)
        "db_env_user" -> pure (Db user)
        "oidc" -> pure (Oidc user)
        _ -> fail "unknown Weaviate user type"
    groups <- readObjects api (rolePath name <> "/group-assignments") $ \entry -> do
      kind <- entry .: "groupType"
      unless (kind == ("oidc" :: Text)) $ fail "unknown Weaviate group type"
      Group <$> entry .: "groupId"
    pure [(who, Set.singleton name) | who <- users ++ groups]
  pure (Map.fromListWith Set.union (concat entries))

apply :: Api -> Grants -> IO ()
apply api wanted = when (wanted.strict || not (Map.null wanted.roles && Map.null wanted.grants)) $ do
  roles <- Map.fromList <$> readObjects api "/authz/roles" (\o -> (,) <$> o .: "name" <*> o .: "permissions")
  let permanent = Set.fromList ["root", "read-only"]
      builtins = permanent <> Set.fromList ["admin", "viewer"]
      names = Map.keysSet roles
      obsolete = if wanted.strict then names `Set.difference` (builtins <> Map.keysSet wanted.roles) else Set.empty
      assigned values who = Map.findWithDefault Set.empty who values
      change who op values = unless (Set.null values) $ do
        let (path, key, kind) = subject who
        post api (path <> op) (object [key .= kind, "roles" .= values])
  when (wanted.strict && not (builtins `Set.isSubsetOf` names)) $ fail "incomplete Weaviate role inventory"
  unless (Set.unions (Map.elems wanted.grants) `Set.isSubsetOf` (names <> Map.keysSet wanted.roles)) $
    fail "a grant references an unknown role"
  current <-
    if wanted.strict
      then inventory api (names `Set.difference` (permanent <> obsolete))
      else Map.traverseWithKey (\who _ -> direct api who) wanted.grants
  -- A role's permissions may expand. Revoke obsolete assignments first.
  -- Deleting a custom role also removes its assignments.
  forM_ (Map.toList current) $ \(who, old) ->
    change who "/revoke" (old `Set.difference` (permanent <> obsolete <> assigned wanted.grants who))
  forM_ obsolete (delete api . rolePath)
  forM_ (Map.toList wanted.roles) $ \(name, permissions) -> case Map.lookup name roles of
    Nothing -> post api "/authz/roles" (object ["name" .= name, "permissions" .= permissions])
    Just old -> do
      let update op values =
            unless (Set.null values) $
              post api (rolePath name <> op) (object ["permissions" .= values])
      update "/remove-permissions" (old `Set.difference` permissions)
      update "/add-permissions" (permissions `Set.difference` old)
  forM_ (Map.toList wanted.grants) $ \(who, values) ->
    change who "/assign" (values `Set.difference` assigned current who)
