module Collections (Collections, apply) where

import Api (Api, get, post, put, segment)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.Char (isUpper)
import Data.List (partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

data Property = Property {name :: Text, fields :: Object, nested :: [Property]} deriving (Eq)

data Collection = Collection Object [Property]

type Collections = Map Text Collection

instance ToJSON Property where
  toJSON p
    | null p.nested = Object p.fields
    | otherwise = Object (KM.insert "nestedProperties" (toJSON p.nested) p.fields)

properties :: Key -> Object -> Parser [Property]
properties field o = do
  items <- o .:? field .!= []
  parsed <- forM items $ \p -> do
    raw <- p .: "name"
    let key = if field == "properties" then T.toLower (T.take 1 raw) <> T.drop 1 raw else raw
    when (T.null key) $ fail "missing property name"
    children <- properties "nestedProperties" p
    pure (Property key (KM.insert "name" (String key) (KM.delete "nestedProperties" p)) children)
  unless (Map.size (index parsed) == length parsed) $ fail "duplicate property name"
  pure parsed

index :: [Property] -> Map Text Property
index props = Map.fromList [(p.name, p) | p <- props]

instance FromJSON Collection where
  parseJSON = withObject "collection" $ \o ->
    Collection (KM.delete "properties" o) <$> properties "properties" o

-- Update takes the complete schema. Keep defaults, unrelated fields and
-- property order, and use the separate endpoint to add properties.
overlay :: Value -> Value -> Value
overlay (Object wanted) (Object current) = Object (KM.unionWith overlay wanted current)
overlay wanted _ = wanted

merge :: [Property] -> [Property] -> ([Property], [Property])
merge wanted current = (map update current, filter (\p -> Map.notMember p.name live) wanted)
  where
    patches = index wanted
    live = index current
    update p = case Map.lookup p.name patches of
      Nothing -> p
      Just patch ->
        let (kept, added) = merge patch.nested p.nested
         in Property p.name (KM.unionWith overlay patch.fields p.fields) (kept ++ added)

inventory :: Object -> Parser Collections
inventory response = do
  classes <- response .: "classes" .!= []
  Map.fromList <$> forM classes (\c -> (,) <$> c .: "class" <*> parseJSON (Object c))

apply :: Api -> Collections -> IO ()
apply api desired = unless (Map.null desired) $ do
  current <- get api "/schema" >>= either fail pure . parseEither inventory
  -- Create all classes before adding references between them.
  additions <- forM (Map.toList desired) $ \(name, Collection fields props) -> do
    let path = "/schema/" <> segment name
        addFields settings ps = Object (KM.insert "properties" (toJSON ps) settings)
        isReference p = case KM.lookup "dataType" p.fields of
          Just (Array types) -> any (\case String t -> maybe False (isUpper . fst) (T.uncons t); _ -> False) types
          _ -> False
    missing <- case Map.lookup name current of
      Nothing -> do
        let (refs, ordinary) = partition isReference props
        post api "/schema" (addFields (KM.insert "class" (String name) fields) ordinary)
        pure refs
      Just (Collection live existing) -> do
        let merged = KM.unionWith overlay fields live
            (updated, added) = merge props existing
        when (merged /= live || updated /= existing) $
          put api path (addFields merged updated)
        pure added
    pure (path, missing)
  forM_ additions $ \(path, added) ->
    forM_ added $ \prop -> post api (path <> "/properties") (toJSON prop)
