{-# LANGUAGE OverloadedStrings #-}

module API where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception, SomeException, catch, fromException, throwIO)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Either (isRight)
import Data.IORef
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.IO.Exception (IOException (ioe_description, ioe_filename))
import IDR.Common.Log (logLine, trySync)
import IDR.Kubernetes.Client (Body (ApplyPatch, JSON, JSONPatch, None), Client, Endpoint (Endpoint), Failure (..), exchange, newClient)
import Network.HTTP.Client (HttpException (HttpExceptionRequest), HttpExceptionContent (..))
import Network.HTTP.Types (parseQueryText)
import Plan
import Report (Report, requestCounts, tally)
import Text.Read (readMaybe)

data API = API
  { kube :: Client,
    -- The path of the API on its server, from the server's URL.
    prefix :: Text,
    discovery :: IORef (Map.Map Text [Value]),
    -- Whether the last request reached a working API.
    reachable :: IORef Bool,
    -- What the run waits for that bootstrap installs, while it waits.
    awaiting :: IORef (Maybe String),
    runReport :: Report
  }

apiClient :: Text -> Text -> FilePath -> Map.Map Text FilePath -> IORef Bool -> IORef (Maybe String) -> Report -> IO API
apiClient url serverName ca paths answered missing report = do
  cert <- credential paths "cert"
  key <- credential paths "certKey"
  (authority, path) <- maybe (fail "The Kubernetes API needs an HTTPS endpoint") (pure . T.breakOn "/") (T.stripPrefix "https://" url)
  connection <- newClient (Endpoint ("https://" <> authority) (if T.null serverName then Nothing else Just serverName) ca cert key)
  cache <- newIORef Map.empty
  pure (API connection path cache answered missing report)

-- A write that took effect, for the journal and the run's metrics.
changed :: API -> Text -> Text -> IO ()
changed api action path = do
  modifyIORef' (tally (runReport api)) (Map.insertWith (+) action 1)
  logLine ("Kubernetes object " ++ T.unpack action ++ ": " ++ T.unpack path)

data Method = Get | Create | Apply | Patch | Delete deriving (Eq, Show)

newtype Pending = Pending String deriving (Show)

instance Exception Pending

-- Ends a run that may succeed later without any change here. Unprepared:
-- what bootstrap installs for the declaration, such as a namespace, an
-- admission policy, rights or a custom resource definition, is missing.
-- Importing: the Pods of a rollout wait for images that their workers have
-- yet to import.
data Stopped = TimedOut | Busy | Unprepared String | Importing String deriving (Eq)

instance Show Stopped where
  show TimedOut = "Kubernetes apply timed out"
  show Busy = "Another Kubernetes application is running"
  show (Unprepared reason) = reason ++ ". Waiting for the cluster's bootstrap to install what the declaration needs"
  show (Importing workload) = "The Pods of " ++ workload ++ " wait for images that their workers have not imported"

instance Exception Stopped

retry :: String -> IO a
retry = throwIO . Pending

-- A run that times out here waits for bootstrap, not for the API.
awaitBootstrap :: API -> String -> IO a
awaitBootstrap api reason = writeIORef (awaiting api) (Just reason) >> retry reason

bootstrapped :: API -> IO ()
bootstrapped api = writeIORef (awaiting api) Nothing

-- Retry only within the caller's deadline. No automatic retry for an
-- ambiguous mutation, failed authorization or unverified identity.
untilReady :: IO a -> IO a
untilReady action = retryFrom () (pure ()) (const action)

-- After a conflict, re-read just the object whose precondition changed.
retryFrom :: a -> IO a -> (a -> IO b) -> IO b
retryFrom initial refresh action = loop "" (pure initial)
  where
    loop previous readCurrent =
      (readCurrent >>= action) `catch` \(Pending msg) -> do
        when (previous /= msg) (logLine msg)
        threadDelay 1000000
        loop msg refresh

-- The client follows no redirects and never sends a write twice. Failures
-- leave out the text of the answer: API diagnostics may quote secrets.
request :: API -> Method -> Text -> Value -> IO (Int, Value)
request api method path body = do
  let (location, query) = T.breakOn "?" path
      (verb, content) = case method of
        Get -> ("GET", None)
        Create -> ("POST", JSON body)
        Apply -> ("PATCH", ApplyPatch body)
        Patch -> ("PATCH", JSONPatch body)
        Delete -> ("DELETE", JSON body)
      dryRun = "dryRun=All" `T.isInfixOf` query
      operation
        | dryRun = "dry_run"
        | method == Get || location == reviewPath = "read"
        | otherwise = "write"
      send = do
        modifyIORef' (requestCounts (runReport api)) (Map.insertWith (+) operation 1)
        trySync (exchange (kube api) verb (prefix api <> location) [(k, fromMaybe "" v) | (k, v) <- parseQueryText (T.encodeUtf8 query)] content)
  first <- send
  -- A starting API can accept TLS before its RBAC informers have synced.
  -- Confirm a denied read once. Never repeat an uncertain mutation.
  answer <- case first of
    Right (403, _) | method == Get -> threadDelay 1000000 >> send
    _ -> pure first
  let -- A dry run that the API answers with a server error, as for a patch
      -- that it cannot type or a webhook that it cannot call, found a
      -- working API: a run that it keeps refusing fails and is not
      -- repeated. The client reports an answer of 500 or above with its code.
      refusal = case answer of
        Left failure
          | dryRun,
            Just (Failure reason) <- fromException failure,
            Just code <- readMaybe (T.unpack (snd (T.breakOnEnd ": HTTP " (T.pack reason)))),
            code `notElem` [502, 503, 504 :: Int] ->
              Just code
        _ -> Nothing
  writeIORef (reachable api) (isRight answer || isJust refusal)
  case (answer, refusal) of
    (Right (status, v), _)
      | v /= Null -> pure (status, v)
      -- A path that the API does not serve, such as that of a missing API
      -- group, answers in plain text.
      | status == 404 && method == Get -> pure (404, Null)
    (_, Just code) -> retry ("Kubernetes " ++ show code ++ " at " ++ T.unpack location)
    _
      | method == Get || dryRun -> retry $ case answer of
          Left failure | Just (Failure reason) <- fromException failure -> "Kubernetes API unavailable at " ++ reason
          _ -> "Kubernetes transport failure at " ++ T.unpack location ++ either (maybe "" (": " ++) . explain) (const "") answer
      | otherwise -> fail ("Unknown result of " ++ show method ++ " at " ++ T.unpack path)

-- Why a connection failed. Any other exception may quote an answer.
explain :: SomeException -> Maybe String
explain e = case fromException e of
  Just (HttpExceptionRequest _ content) -> case content of
    InternalException reason -> Just (brief reason)
    ConnectionFailure reason -> Just (brief reason)
    ConnectionTimeout -> Just "timed out while connecting"
    ResponseTimeout -> Just "timed out without an answer"
    _ -> Nothing
  _ -> Nothing
  where
    brief reason = take 200 . unwords . words $ case fromException reason of
      -- Without the number of the socket, which would make a repeated
      -- failure look like a new one.
      Just failure | Nothing <- ioe_filename failure -> ioe_description failure
      _ -> show reason

success :: Text -> (Int, Value) -> IO Value
success path (status, v)
  | status >= 200 && status < 300 = pure v
  | status `elem` [409, 429] = retry message
  -- The drain controller replaces one Pod under this short lock.
  | status `elem` [403, 422] && "locked while one of its Pods is replaced" `T.isInfixOf` txt v ["message"] = retry ("Waiting for a Pod replacement at " ++ T.unpack path)
  -- RBAC, not admission, refused it: bootstrap grants the declaration's rights.
  | status == 403 && all (`T.isInfixOf` txt v ["message"]) ["is forbidden: User \"", "\" cannot "] = throwIO (Unprepared message)
  | otherwise = fail message
  where
    message = "Kubernetes " ++ show status ++ " at " ++ T.unpack path

writeObject :: API -> Method -> Text -> Value -> IO Value
writeObject api method path body = request api method path body >>= writeResult method path

writeResult :: Method -> Text -> (Int, Value) -> IO Value
writeResult method path result@(code, _) =
  if method == Patch && code == 422 then retry ("Changed precondition at " ++ T.unpack path) else success path result

get :: API -> Text -> IO Value
get api path = untilReady $ request api Get path Null >>= success path

lookupObject :: API -> Text -> IO (Maybe Value)
lookupObject api path = untilReady $ do
  result@(status, v) <- request api Get path Null
  if status == 404 && not (T.null (txt v ["details", "name"]))
    then pure Nothing
    else do
      existing <- success path result
      when (T.null (uid existing) || T.null (rv existing)) (fail "Object without UID or resourceVersion")
      pure (Just existing)

base :: Text -> Text
base "v1" = "/api/v1"
base version = "/apis/" <> version

collection :: API -> Text -> Text -> Text -> IO Text
collection api ns version resourceKind =
  untilReady $
    discover api ns version resourceKind
      -- Such as the definition of a custom resource in bootstrap's infrastructure
      >>= maybe (awaitBootstrap api ("Waiting for discovery of " ++ T.unpack (version <> "/" <> resourceKind))) (<$ bootstrapped api)

-- The collection of a kind, if discovery shows it.
discover :: API -> Text -> Text -> Text -> IO (Maybe Text)
discover api ns version resourceKind = do
  cache <- readIORef (discovery api)
  listed <- case Map.lookup version cache of
    Just available -> pure available
    Nothing -> do
      result <- request api Get (base version) Null
      if fst result == 404
        then pure []
        else do
          details <- success (base version) result
          let available = items (field details "resources")
          modifyIORef' (discovery api) (Map.insert version available)
          pure available
  case [(txt r ["name"], field r "namespaced") | r <- listed, txt r ["kind"] == resourceKind, segment (txt r ["name"])] of
    [(plural, Bool namespaced)] -> do
      unless (namespaced == not (T.null ns)) (fail ("Wrong scope for " ++ T.unpack resourceKind))
      pure (Just (base version <> (if namespaced then "/namespaces/" <> ns else "") <> "/" <> plural))
    [] -> Nothing <$ modifyIORef' (discovery api) (Map.delete version)
    _ -> fail ("Ambiguous API for " ++ T.unpack (version <> "/" <> resourceKind))

verifyScope :: API -> Text -> Scope -> IO ()
verifyScope api expected scope = untilReady $ case probe scope of
  Nothing -> unless (T.null (namespace scope)) (fail "Missing namespace policy")
  Just proof -> do
    let ns = namespace scope
        path = "/api/v1/namespaces/" <> ns
    authority <- lookupObject api path >>= maybe (throwIO (Unprepared ("Missing namespace " ++ T.unpack ns))) pure
    unless
      (annotation authority "idr.io/namespace-owner" == expected && txt authority ["status", "phase"] == "Active")
      (fail ("Missing exclusive ownership of " ++ T.unpack ns))
    let sentinel = object ["apiVersion" .= String "v1", "kind" .= String "ConfigMap", "metadata" .= object ["name" .= String "idr-state-probe", "namespace" .= ns]]
    (status, reply) <- request api Create (path <> "/configmaps?dryRun=All") sentinel
    unless (status `elem` [403, 422] && proof `T.isInfixOf` txt reply ["message"]) $
      if status == 401 || "Only declared writers" `T.isInfixOf` txt reply ["message"]
        then fail ("Publisher is not authorized in " ++ T.unpack ns)
        else awaitBootstrap api ("Admission not confirmed in " ++ T.unpack ns)
    bootstrapped api

reviewPath :: Text
reviewPath = "/apis/authorization.k8s.io/v1/selfsubjectrulesreviews"

-- Fails unless RBAC grants these rules in the namespace, as bootstrap does
-- for the declaration, or cluster-wide without one. A review that is refused
-- or incomplete proves nothing missing.
requireRights :: API -> Text -> [Value] -> IO ()
requireRights api ns needed = do
  let -- A review needs a namespace. That of any includes the cluster-wide grants.
      review = object ["apiVersion" .= String "authorization.k8s.io/v1", "kind" .= String "SelfSubjectRulesReview", "spec" .= object ["namespace" .= if T.null ns then "default" else ns]]
  result@(status, _) <- request api Create reviewPath review
  unless (status == 403) $ do
    reply <- success reviewPath result
    let strings r k = [t | String t <- items (field r k)]
        names r = if null (strings r "resourceNames") then [Nothing] else map Just (strings r "resourceNames")
        -- As RBAC matches a request. A rule can name a subresource of all
        -- resources, such as */scale.
        allows verb group resource objectName r =
          any (`elem` ["*", verb]) (strings r "verbs")
            && any (`elem` ["*", group]) (strings r "apiGroups")
            && any (\x -> x `elem` ["*", resource] || ("/" `T.isInfixOf` resource && x == "*" <> T.dropWhile (/= '/') resource)) (strings r "resources")
            && (null (strings r "resourceNames") || maybe False (`elem` strings r "resourceNames") objectName)
        granted = items (at reply ["status", "resourceRules"])
        missing =
          [ verb <> " " <> resource <> maybe "" ("/" <>) objectName
          | need <- needed,
            verb <- strings need "verbs",
            group <- strings need "apiGroups",
            resource <- strings need "resources",
            objectName <- names need,
            not (any (allows verb group resource objectName) granted)
          ]
    case missing of
      first : _ | at reply ["status", "incomplete"] /= Bool True -> throwIO (Unprepared ("Missing the right to " ++ T.unpack first ++ " in " ++ if T.null ns then "the cluster" else T.unpack ns))
      _ -> pure ()
