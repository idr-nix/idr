{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Plan where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.Log (trySync)
import IDR.Common.Process (ChildStderr (InheritStderr), filterBytes, readProcessBytes)
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Text.Read (readMaybe)

data Plan = Plan {owner :: Text, scopes :: [Scope]} deriving (Generic, FromJSON, ToJSON)

data Scope = Scope {namespace :: Text, resources :: [Value], files :: [FilePath], retire :: [Value], probe :: Maybe Text, retryToken :: Maybe Bool} deriving (Generic, FromJSON, ToJSON)

obj :: Value -> Object
obj (Object o) = o
obj _ = K.empty

field :: Value -> Key -> Value
field v k = maybe Null id (K.lookup k (obj v))

at :: Value -> [Key] -> Value
at = foldl field

txt :: Value -> [Key] -> Text
txt v ks = case at v ks of
  String x -> x
  _ -> ""

items :: Value -> [Value]
items (Array xs) = toList xs
items _ = []

put :: Key -> Value -> Value -> Value
put k x = Object . K.insert k x . obj

dropField :: Key -> Value -> Value
dropField k = Object . K.delete k . obj

metadata :: Value -> Value
metadata v = field v "metadata"

modifyMetadata :: (Value -> Value) -> Value -> Value
modifyMetadata f v = put "metadata" (f (metadata v)) v

annotation :: Value -> Key -> Text
annotation v k = txt v ["metadata", "annotations", k]

annotate :: Key -> Text -> Value -> Value
annotate k x = modifyMetadata (\m -> put "annotations" (put k (String x) (field m "annotations")) m)

segment :: Text -> Bool
segment s = not (T.null s) && s /= "." && s /= ".." && T.all (\c -> c `elem` (['A' .. 'Z'] ++ ['a' .. 'z'] ++ ['0' .. '9'] ++ ".-_:")) s

apiVersion, kind, name, uid, rv :: Value -> Text
apiVersion v = txt v ["apiVersion"]
kind v = txt v ["kind"]
name v = txt v ["metadata", "name"]
uid v = txt v ["metadata", "uid"]
rv v = txt v ["metadata", "resourceVersion"]

atVersion :: Value -> Value -> Value
atVersion live = modifyMetadata (put "uid" (String (uid live)) . put "resourceVersion" (String (rv live)))

identity :: Value -> (Text, Text, Text)
identity v = (fst (T.breakOnEnd "/" (apiVersion v)), kind v, name v)

wave :: Value -> Maybe Int
wave v = case at v ["metadata", "annotations", "idr.io/wave"] of
  Null -> Just 0
  String s -> readMaybe (T.unpack s)
  _ -> Nothing

load :: FilePath -> IO Plan
load path = either fail pure . eitherDecodeStrict' =<< B.readFile path

-- Flatten manifests once at build time. Files may come from third-party
-- renderers. They have no authority to name the service's credentials.
validate :: FilePath -> FilePath -> IO ()
validate source target = do
  plan <- load source
  checked <- forM (scopes plan) $ \s -> do
    docs <- concat <$> mapM readDocs (files s)
    flattened <- mapM canonical (concatMap flatten (resources s ++ docs))
    let ns = namespace s
        normalized = map (if T.null ns then id else modifyMetadata (put "namespace" (String ns))) flattened
        ids = map identity flattened ++ [(fst (T.breakOnEnd "/" (apiVersion r)), kind r, txt r ["name"]) | r <- retire s]
        repeated = Map.keys (Map.filter (> (1 :: Int)) (Map.fromListWith (+) [(i, 1) | i <- ids]))
        place = if T.null ns then "" else " in " <> ns
        refuse v why = fail (T.unpack (kind v <> "/" <> name v <> place) ++ ": " ++ why)
    forM_ (take 1 repeated) $ \(_, k, n) -> fail ("Duplicate desired or retired Kubernetes resource: " ++ T.unpack (k <> "/" <> n <> place))
    mapM_
      ( \v -> do
          check v (name v)
          when (apiVersion v == "v1" && kind v == "Secret") $
            forM_ ["data", "stringData"] $ \key -> case K.lookup key (obj v) of
              Nothing -> pure ()
              Just (Object entries) | not (K.member "__idrCredential" entries) -> pure ()
              _ -> refuse v "Secret data and stringData must be maps of keys to values"
          let m = obj (metadata v)
          unless (field (metadata v) "namespace" `elem` [Null, String ns]) (refuse v "Resource outside declared namespace")
          when (any (`K.member` m) ["uid", "resourceVersion", "managedFields", "deletionTimestamp", "generateName", "ownerReferences"] || K.member "status" (obj v)) (refuse v "Server state or controller child in declaration")
          when (any (\k -> K.member k (obj (field (metadata v) "annotations"))) ["idr.io/state", "helm.sh/hook", "kubectl.kubernetes.io/last-applied-configuration"]) (refuse v "Reserved state annotation or Helm hook in declaration")
          when (at v ["spec", "template", "metadata", "annotations", secretsAnnotation] /= Null) (refuse v "Reserved idr.io/secrets annotation in a Pod template")
          when (apiVersion v == "v1" && kind v == "Secret" && name v == secretsKeyName) (refuse v "Reserved Secret name")
          when (wave v == Nothing) (refuse v "idr.io/wave must be an integer string")
      )
      flattened
    mapM_ (\r -> check r (txt r ["name"]) >> unless (segment (txt r ["uid"])) (fail ("Retirement requires UID: " ++ T.unpack (kind r <> "/" <> txt r ["name"] <> place)))) (retire s)
    pure s {files = [], resources = normalized}
  BL.writeFile target (encode plan {scopes = checked})
  where
    check v n =
      unless
        ( segment n && segment (kind v) && case T.splitOn "/" (apiVersion v) of
            [a, b] -> segment a && segment b
            ["v1"] -> True
            _ -> False
        )
        (fail ("Invalid Kubernetes identity: " ++ T.unpack (apiVersion v <> " " <> kind v <> " " <> n)))
    flatten v
      | kind v == "List", Array xs <- field v "items" = concatMap flatten (toList xs)
      | otherwise = [v]
    -- The API returns the values of a Secret in this form, and a rollback
    -- compares them.
    canonical v
      | apiVersion v == "v1" && kind v == "Secret",
        Object entries <- field v "data" =
          (\encoded -> put "data" (Object encoded) v) <$> traverse (reencoded v) entries
      | otherwise = pure v
    reencoded v (String x) = case Base64.decode (T.encodeUtf8 (T.filter (`notElem` ['\r', '\n']) x)) of
      Right bytes -> pure (String (T.decodeUtf8 (Base64.encode bytes)))
      Left _ -> fail ("Secret " ++ T.unpack (name v) ++ ": data must be base64")
    reencoded _ x = pure x
    readDocs path = do
      (status, output) <- readProcessBytes InheritStderr "idr-kubernetes-manifests" [path]
      unless (status == ExitSuccess) (fail ("Invalid manifest " ++ path))
      docs <- either fail pure (eitherDecodeStrict' output)
      when (any marker docs) (fail ("Reserved credential reference in rendered manifest " ++ path))
      pure (filter (/= Null) docs)

-- In a Pod template, the digest of the declared Secrets that it reads.
secretsAnnotation :: Key
secretsAnnotation = "idr.io/secrets"

-- The Secret of each namespace that holds the key of these digests.
secretsKeyName :: Text
secretsKeyName = "idr-secrets-key"

marker :: Value -> Bool
marker (Object o) = K.member "__idrCredential" o || any marker o
marker (Array a) = any marker a
marker _ = False

snapshot :: Map.Map Text FilePath -> Plan -> IO Plan
snapshot paths plan = do
  loaded <- forM (scopes plan) $ \s -> do
    manifests <- mapM render (resources s)
    pure s {resources = manifests}
  pure plan {scopes = loaded}
  where
    render v | apiVersion v == "v1" && kind v == "Secret" = do
      binary <- traverse (walk True) (obj (field v "data"))
      strings <- traverse (walk False) (obj (field v "stringData"))
      encoded <- traverse (\case String x -> pure (b64 (T.encodeUtf8 x)); _ -> fail "Invalid Secret stringData") strings
      let fields = K.union encoded binary
      when (txt v ["type"] == "kubernetes.io/tls") (checkTLS (name v) fields)
      walk False (put "data" (Object fields) (dropField "stringData" v))
    render v = walk False v
    b64 = String . T.decodeUtf8 . Base64.encode
    walk binary v@(Object o)
      | Number i <- field v "__idrCredential",
        let n = round i :: Integer,
        K.size o == 1 = do
          bytes <- B.readFile =<< credential paths ("payload" <> T.pack (show n))
          if binary then pure (b64 bytes) else either (const (fail "Non-UTF8 secret outside Secret.data")) (pure . String) (T.decodeUtf8' bytes)
    walk _ (Object o) = Object <$> traverse (walk False) o
    walk _ (Array a) = Array <$> traverse (walk False) a
    walk _ x = pure x

checkTLS :: Text -> Object -> IO ()
checkTLS secret fields = do
  valid <- pairedTLS secret fields
  unless valid (fail ("Secret " ++ T.unpack secret ++ ": Expired TLS certificate"))

-- Whether the certificate is still valid. Fails unless the certificate and
-- the key belong together.
pairedTLS :: Text -> Object -> IO Bool
pairedTLS secret fields = do
  let refuse why = fail ("Secret " ++ T.unpack secret ++ ": " ++ why)
      decoded fieldName = either (const (refuse "Invalid TLS secret data")) pure (Base64.decode (T.encodeUtf8 (txt (Object fields) [fieldName])))
      public fieldName args = do
        bytes <- decoded fieldName
        (code, output, _) <- filterBytes "openssl" args bytes
        unless (code == ExitSuccess && not (B.null output)) (refuse "Invalid TLS credential")
        pure output
  cert <- public "tls.crt" ["x509", "-pubkey", "-noout"]
  private <- public "tls.key" ["pkey", "-pubout", "-passin", "pass:"]
  unless (cert == private) (refuse "TLS certificate and key differ")
  (code, _, _) <- decoded "tls.crt" >>= filterBytes "openssl" ["x509", "-noout", "-checkend", "0"]
  pure (code == ExitSuccess)

-- What the machine's secrets hold, as a Secret's data and as text have it.
-- A previous value whose file is missing cannot be restored.
heldValues :: Map.Map Text FilePath -> IO [Value]
heldValues paths = concat <$> mapM forms [path | (key, path) <- Map.toList paths, key `notElem` ["cert", "certKey"]]
  where
    forms path = either (const []) spellings <$> trySync (B.readFile path)
    spellings bytes = String (T.decodeUtf8 (Base64.encode bytes)) : either (const []) (pure . String) (T.decodeUtf8' bytes)

credential :: Map.Map Text FilePath -> Text -> IO FilePath
credential paths key = maybe (fail ("Missing credential " ++ T.unpack key)) pure (Map.lookup key paths)

exportManifests :: FilePath -> FilePath -> IO ()
exportManifests file target = do
  plan <- load file
  let docs = concatMap resources (scopes plan)
  when (any marker docs) (fail "This declaration contains runtime credentials. Use the full Kubernetes state command.")
  createDirectoryIfMissing True target
  forM_ (zip [1 :: Int ..] docs) $ \(index, doc) ->
    BL.writeFile (target </> show index ++ ".json") (encode (annotate "idr.io/state" (owner plan) doc))
