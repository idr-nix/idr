{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Reads of single objects over a kept connection. Most operations only
-- confirm what is there, and starting kubectl for each of them would
-- dominate a deployment. Where this gives no answer, kubectl decides.
module Reader (Reader, open, consult, scoped) where

import Control.Exception (SomeException, fromException)
import Control.Monad (when)
import Data.Aeson
import Data.Foldable (toList)
import Data.IORef
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Kubernetes.Client (Body (None), Client, Endpoint (..), newClient, request)
import Network.HTTP.Client (HttpException (HttpExceptionRequest))
import Plan
import System.Timeout (timeout)

data Reader = Reader
  { endpoint :: Endpoint,
    connection :: IORef (Maybe Client),
    -- Plural name, and whether it is namespaced, by API version and kind.
    kinds :: IORef (Map.Map (Text, Text) (Text, Bool)),
    -- Objects in a row that only kubectl could read, and why.
    misses :: IORef (Int, String)
  }

-- Takes the module's own kubeconfig, which is JSON and names files only.
-- The client supports neither a token nor a path in the server's URL.
open :: FilePath -> IO (Maybe Reader)
open config = do
  v <- load config
  let only list key = case field v list of
        Array xs | [x] <- toList xs -> field x key
        _ -> Null
      cluster' = only "clusters" "cluster"
      user = only "users" "user"
      file o key = T.unpack (text o [key])
      url = text cluster' ["server"]
      prefix = T.dropWhile (/= '/') (T.drop (T.length "https://") url)
      serverName = text cluster' ["tls-server-name"]
      target = Endpoint url (if T.null serverName then Nothing else Just serverName) (file cluster' "certificate-authority") (file user "client-certificate") (file user "client-key")
  if null (certFile target) || prefix `notElem` ["", "/"]
    then pure Nothing
    else Just <$> (Reader target <$> newIORef Nothing <*> newIORef Map.empty <*> newIORef (0, ""))

data Answer = Answer (Maybe Value) | WrongScope | Unknown String

consult :: IO () -> Maybe Reader -> Value -> IO (Maybe Value) -> IO (Maybe Value)
consult _ Nothing _ kubectl = kubectl
consult onGet (Just reader) doc kubectl = do
  (missed, said) <- readIORef (misses reader)
  if missed >= 3
    then kubectl
    else
      ask onGet reader doc >>= \case
        Answer found -> found <$ writeIORef (misses reader) (0, said)
        WrongScope -> fail ("Wrong scope for " ++ T.unpack (identity doc))
        Unknown reason -> do
          -- It throws when the API is unavailable to it as well.
          found <- kubectl
          when (reason /= said) (logLine ("Reading through kubectl: " ++ reason))
          found <$ writeIORef (misses reader) (missed + 1, reason)

-- Whether the API has confirmed that the object needs its namespace, or none.
scoped :: Maybe Reader -> Value -> IO Bool
scoped Nothing _ = pure False
scoped (Just reader) doc = maybe False ((== hasNamespace doc) . snd) . Map.lookup (kindOf doc) <$> readIORef (kinds reader)

kindOf :: Value -> (Text, Text)
kindOf doc = (text doc ["apiVersion"], kind doc)

hasNamespace :: Value -> Bool
hasNamespace doc = namespace doc /= ""

ask :: IO () -> Reader -> Value -> IO Answer
ask onGet reader doc = do
  result <- trySync . timeout 8000000 $ do
    client <- readIORef (connection reader) >>= maybe connect pure
    known <- Map.lookup (kindOf doc) <$> readIORef (kinds reader)
    maybe (discover client) (pure . Just) known >>= \case
      Nothing -> pure (Unknown ("API discovery does not list " ++ T.unpack (kind doc)))
      Just (plural', namespaced)
        | namespaced /= hasNamespace doc -> pure WrongScope
        | otherwise -> do
            let path = T.intercalate "/" ([root] ++ (if namespaced then ["namespaces", namespace doc] else []) ++ [plural', name doc])
            judge <$> fetch client path
  pure (either (Unknown . explain) (fromMaybe (Unknown "timed out")) result)
  where
    version' = text doc ["apiVersion"]
    root = (if T.any (== '/') version' then "/apis/" else "/api/") <> version'
    connect = do
      client <- newClient (endpoint reader)
      client <$ writeIORef (connection reader) (Just client)
    fetch client path = onGet >> request client "GET" path [] None
    discover client = do
      (_, v) <- fetch client root
      let served = case field v "resources" of
            Array xs -> [((version', text r ["kind"]), (text r ["name"], field r "namespaced" == Bool True)) | r <- toList xs, not (T.any (== '/') (text r ["name"]))]
            _ -> []
      modifyIORef' (kinds reader) (Map.union (Map.fromList served))
      pure (lookup (kindOf doc) served)
    -- Only the API's own statement about this object proves its absence. A
    -- path that is not served yet also gives a 404.
    judge = \case
      (200, v) | uid v /= "" -> Answer (Just v)
      (404, v) | kind v == "Status", text v ["reason"] == "NotFound", text v ["details", "name"] == name doc -> Answer Nothing
      (code, _) -> Unknown ("HTTP " ++ show code)

-- Without the request, which an HttpException shows over many lines.
explain :: SomeException -> String
explain e = take 200 . unwords . words $ case fromException e of
  Just (HttpExceptionRequest _ content) -> show content
  _ -> describe e
