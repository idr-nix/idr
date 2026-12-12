-- | Helpers for the JSON of Grafana's objects and of the bundle.
module IDR.Grafana.Provision.Json
  ( field,
    textField,
    boolField,
    setField,
    dropFields,
    covers,
    secretNames,
    withSecrets,
    digestOf,
    canonical,
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as LBS
import Data.Char (isSpace)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Vector qualified as Vector

field :: Text -> Value -> Maybe Value
field name (Object object) = KeyMap.lookup (Key.fromText name) object
field _ _ = Nothing

textField :: Text -> Value -> Maybe Text
textField name value = case field name value of
  Just (String text) -> Just text
  _ -> Nothing

boolField :: Text -> Value -> Bool
boolField name value = field name value == Just (Bool True)

setField :: Text -> Value -> Value -> Value
setField name new (Object object) = Object (KeyMap.insert (Key.fromText name) new object)
setField name new _ = Object (KeyMap.singleton (Key.fromText name) new)

dropFields :: [Text] -> Value -> Value
dropFields names (Object object) = Object (foldr (KeyMap.delete . Key.fromText) object names)
dropFields _ value = value

-- | A secret of the bundle: the name of the unit's credential that holds it.
secretName :: Value -> Maybe Text
secretName (Object object)
  | KeyMap.size object == 1,
    Just (String name) <- KeyMap.lookup "__idr_secret" object =
      Just name
secretName _ = Nothing

secretNames :: Value -> [Text]
secretNames value = case (secretName value, value) of
  (Just name, _) -> [name]
  (_, Object object) -> concatMap secretNames (KeyMap.elems object)
  (_, Array values) -> concatMap secretNames (Vector.toList values)
  _ -> []

-- | Puts each secret's text, without surrounding white space, in its place.
withSecrets :: (Text -> IO Text) -> Value -> IO Value
withSecrets readSecret value = case (secretName value, value) of
  (Just name, _) -> String . Text.dropAround isSpace <$> readSecret name
  (_, Object object) -> Object <$> traverse (withSecrets readSecret) object
  (_, Array values) -> Array <$> traverse (withSecrets readSecret) values
  _ -> pure value

-- | Whether what Grafana holds has every value of the declaration. Grafana
-- adds defaults and fields of its own, and redacts secrets, which the
-- declaration's secrets match.
covers :: Value -> Value -> Bool
covers desired actual = case (desired, actual) of
  _ | Just _ <- secretName desired -> True
  (_, String "[REDACTED]") -> True
  (Object wanted, Object held) ->
    and [covers value (fromMaybe Null (KeyMap.lookup key held)) | (key, value) <- KeyMap.toList wanted]
  (Object wanted, Null) -> KeyMap.null wanted
  (Array wanted, Array held) ->
    Vector.length wanted == Vector.length held && and (Vector.zipWith covers wanted held)
  (Array wanted, Null) -> Vector.null wanted
  (Null, _) -> True
  _ -> desired == actual

-- | JSON with the keys of every object in order, which digests compare.
canonical :: Value -> LBS.ByteString
canonical = Aeson.encode

digestOf :: LBS.ByteString -> Text
digestOf bytes = Text.pack (show (hash (LBS.toStrict bytes) :: Digest SHA256))
