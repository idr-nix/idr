module BranchProtection (apply) where

import Control.Monad (forM_, unless, void)
import Data.Aeson (Object, Value (..), toJSON)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.Char (toLower)
import Data.Foldable (toList)
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing)
import Data.Set qualified as S
import Data.Text qualified as T

-- Forgejo looks up names by lowercase spelling and returns each matching
-- user or team once, with its stored spelling. Status names keep their case.
matches :: Object -> Object -> Bool
matches wanted row = all (\(k, v) -> maybe False (same k v) (K.lookup k row)) (K.toList wanted)
  where
    same k (Array a) (Array b)
      | k `elem` nameLists = names a == names b
      | otherwise = sort (toList a) == sort (toList b)
    same _ (Array a) Null = null a
    same _ a b = a == b
    nameLists =
      [ "push_whitelist_usernames",
        "push_whitelist_teams",
        "merge_whitelist_usernames",
        "merge_whitelist_teams",
        "approvals_whitelist_username",
        "approvals_whitelist_teams"
      ]
    names = S.fromList . map lower . toList
    lower (String name) = String (T.map toLower name)
    lower v = v

-- Forgejo reads each push switch only when its parent is present in the
-- PATCH. Disabling a parent silently clears all switches beneath it.
patch :: String -> Object -> Object -> IO Object
patch path wanted row
  | disables push && enabled whitelist = conflict whitelist
  | (disables push || disables whitelist) && enabled deployKeys = conflict deployKeys
  | otherwise = pure body
  where
    push = "enable_push"
    whitelist = "enable_push_whitelist"
    deployKeys = "push_whitelist_deploy_keys"
    disables k = K.lookup k body == Just (Bool False)
    enabled k = K.lookup k (wanted <> row) == Just (Bool True)
    conflict k = fail ("Branch protection at " ++ path ++ " would clear " ++ Key.toString k ++ ". Set it to false explicitly.")
    body = wanted <> K.filterWithKey (\k _ -> k `elem` parents) row
    parents
      | K.member deployKeys wanted = [push, whitelist]
      | K.member whitelist wanted = [push]
      | otherwise = []

apply :: (B.ByteString -> String -> Object -> IO (Maybe Value)) -> (String -> String) -> String -> M.Map String (Maybe Object) -> IO ()
apply request segment repository rules = do
  let collection = repository ++ "/branch_protections"
      target name = collection ++ "/" ++ segment name
      invalid = fail ("Invalid Forgejo branch protections for " ++ repository)
      named (Object row) | Just (String name) <- K.lookup "rule_name" row = pure (T.unpack name, row)
      named _ = invalid
  -- The endpoint returns the entire collection and ignores pagination.
  result <- request "GET" collection K.empty
  existing <- case result of
    Just (Array rows) -> M.fromList <$> mapM named (toList rows)
    _ -> invalid
  -- Install replacement rules before retiring anything. Forgejo can
  -- silently drop fields or whitelist entries the repository cannot use.
  forM_ (M.toList (M.mapMaybe id rules)) $ \(name, fields) -> do
    let wanted = K.insert "rule_name" (toJSON name) fields
        path = target name
        verify response = case response of
          Just (Object row) | matches wanted row -> pure ()
          _ -> fail ("Branch protection did not apply at " ++ path)
    case M.lookup name existing of
      Nothing -> request "POST" collection wanted >>= verify
      Just row ->
        unless (matches wanted row) $
          patch path fields row >>= request "PATCH" path >>= verify
  forM_ (M.keys (M.intersection (M.filter isNothing rules) existing)) $ \name ->
    void $ request "DELETE" (target name) K.empty
