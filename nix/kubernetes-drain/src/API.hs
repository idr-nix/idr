{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module API where

import Control.Exception (Exception, IOException, displayException, handle, throwIO)
import Control.Monad (when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Char8 qualified as BC
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.IO.Exception (IOErrorType (OtherError), IOException (IOError))
import IDR.Common.Log (trySync)
import IDR.Kubernetes.Client qualified as Kube
import Metrics (count)
import Network.HTTP.Types (parseSimpleQuery)
import Protocol
import System.IO.Error (ioeGetErrorString, isUserError)
import Text.Read (readMaybe)

-- A refusal that clears by itself, such as a Pod still terminating. Begin
-- answers it without taking the turn, and the worker asks again.
newtype Transient = Transient String deriving (Show)

instance Exception Transient

transient :: String -> IO a
transient = throwIO . Transient

passing :: IO a -> IO a
passing = handle (transient . displayException @IOException)

-- The same request can succeed later. Unlike a failed check, this is no user
-- error.
unanswered :: String -> Text -> String -> IO a
unanswered verb path why = ioError (IOError Nothing OtherError (verb ++ " " ++ T.unpack path) why Nothing Nothing)

-- Fails for an answer that says nothing about the object. A grant can be
-- missing while bootstrap still applies the resources of the same deployment.
conclusive :: Text -> Int -> IO ()
conclusive path code = when (code == 403) (unanswered "GET" path ("HTTP " ++ show code))

-- Name what a failed check was about.
about :: Text -> IO a -> IO a
about what = handle $ \e -> if isUserError e then fail (T.unpack what ++ ": " ++ ioeGetErrorString e) else throwIO e

field :: Value -> Key -> Value
field (Object o) k = maybe Null id (K.lookup k o)
field _ _ = Null

at :: Value -> [Key] -> Value
at = foldl field

txt :: Value -> [Key] -> Text
txt v ks = case at v ks of
  String s -> s
  _ -> ""

meta :: Value -> Key -> Text
meta v k = txt v ["metadata", k]

list :: Value -> IO [Value]
list v = case fromJSON v of
  Success xs -> pure xs
  Error _ -> fail "Expected a Kubernetes array"

api :: Server -> String -> Text -> Value -> IO (Int, Value)
api cfg verb path body = do
  -- Dry runs cost the API as much as the write would.
  count "idr_kubernetes_drain_api_requests_total" [("verb", T.pack verb), ("preview", if "dryRun=All" `T.isInfixOf` path then "true" else "false")] 1
  let (route, query) = T.breakOn "?" path
      parameters = [(T.decodeUtf8 k, T.decodeUtf8 v) | (k, v) <- parseSimpleQuery (T.encodeUtf8 (T.drop 1 query))]
      payload = case verb of
        "GET" -> Kube.None
        "PATCH" -> Kube.MergePatch body
        _ -> Kube.JSON body
      -- Every read can retry a 401 or 429, including a read of the lock.
      -- A write needs the exact answer, e.g. a disruption budget's 429.
      send = if verb == "GET" then Kube.request else Kube.exchange
  answer <- trySync (send cfg.kube (BC.pack verb) (cfg.prefix <> route) parameters payload)
  case answer of
    Right (code, v) | v /= Null -> pure (code, v)
    Right (code, _) -> unanswered verb path ("HTTP " ++ show code ++ " without a JSON body")
    Left e -> unanswered verb path (displayException e)

get :: Server -> Text -> IO Value
get cfg path = do
  (code, v) <- api cfg "GET" path Null
  conclusive path code
  check (code == 200) ("GET " ++ T.unpack path ++ " failed with " ++ show code)
  pure v

alive :: Value -> Bool
alive v = all (not . T.null . meta v) ["uid", "resourceVersion"] && at v ["metadata", "deletionTimestamp"] == Null

patch :: Server -> Text -> Value -> [KeyValuePair] -> [KeyValuePair] -> IO (Int, Value)
patch cfg path old metadata updates = do
  check (alive old) "Missing or terminating object"
  api cfg "PATCH" path (object (("metadata" .= object (["uid" .= meta old "uid", "resourceVersion" .= meta old "resourceVersion"] ++ metadata)) : updates))

type KeyValuePair = (Key, Value)

items :: Text -> Value -> IO [Value]
items kind result = do
  check (txt result ["kind"] == kind && txt result ["metadata", "continue"] == "") "Incomplete Kubernetes list"
  list (field result "items")

scheduled :: Value -> Text
scheduled p = txt p ["spec", "nodeName"]

condition :: Value -> Bool
condition v = case fromJSON @[Value] (at v ["status", "conditions"]) of
  Success xs -> [txt c ["status"] | c <- xs, txt c ["type"] == "Ready"] == ["True"]
  _ -> False

quantity :: Bool -> Key -> Value -> Maybe Integer
quantity roundUp resource (String raw) = do
  let (digits, suffix) = T.span (\c -> '0' <= c && c <= '9') raw
  n <- readMaybe (T.unpack digits)
  (num, den) <- lookup suffix ([("n", (1, 10 ^ (9 :: Int))), ("u", (1, 1000000)), ("m", (1, 1000)), ("", (1, 1))] ++ decimal ++ binary ++ exponents)
  let units = if resource == "cpu" then 1000 else 1
  pure ((n * num * units + if roundUp then den - 1 else 0) `div` den)
  where
    decimal = [(s, (1000 ^ i, 1)) | (s, i) <- zip ["k", "M", "G", "T", "P", "E"] [1 :: Int ..]]
    binary = [(s, (1024 ^ i, 1)) | (s, i) <- zip ["Ki", "Mi", "Gi", "Ti", "Pi", "Ei"] [1 :: Int ..]]
    -- The API server keeps the notation of 129e6.
    exponents = [("e" <> T.pack (show i), (10 ^ i, 1)) | i <- [0 .. 18 :: Int]]
quantity _ _ _ = Nothing
