{-# LANGUAGE OverloadedStrings #-}

-- API servers add the authorities that they trust for clients and front
-- proxies to the ConfigMap kube-system/extension-apiserver-authentication,
-- where aggregated APIs read them, and remove only expired ones. A replaced
-- authority that does not expire would stay trusted there. Only the
-- certificates of the bundles that the API servers declare stay.
module Authentication (prune) where

import Control.Exception (SomeException)
import Control.Monad (forM, forM_, unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.Process (ChildStderr (..), filterBytes, readProcessBytes)
import System.Directory (renameFile)
import System.Exit (ExitCode (..))

-- The PEM blocks of certificates, each with its base64 body, which
-- identifies the certificate whatever the line breaks.
certificates :: Text -> [(Text, Text)]
certificates text = case T.breakOn begin text of
  (_, rest)
    | T.null rest -> []
    | otherwise ->
        let (body, after) = T.breakOn end (T.drop (T.length begin) rest)
         in if T.null after
              then []
              else (begin <> body <> end, T.filter (`notElem` (" \t\r\n" :: String)) body) : certificates (T.drop (T.length end) after)
  where
    begin = "-----BEGIN CERTIFICATE-----"
    end = "-----END CERTIFICATE-----"

-- A key of the ConfigMap, its new bundle if it changes, and how many of its
-- certificates the declaration does not contain afterwards.
data Outcome = Outcome Text (Maybe Text) Int

judge :: KeyMap.KeyMap Value -> (Text, Set.Set Text) -> Maybe Outcome
judge live (key, wanted) = case KeyMap.lookup (Key.fromText key) live of
  Just (String bundle) ->
    let present = certificates bundle
        kept = filter ((`Set.member` wanted) . snd) present
        undeclared = length present - length kept
     in Just $
          if null kept || undeclared == 0
            then -- Until an API server publishes a declared certificate, the
            -- declaration can be ahead of all of them.
              Outcome key Nothing undeclared
            else Outcome key (Just (T.concat (map ((<> "\n") . fst) kept))) 0
  _ -> Nothing

-- A candidate that a deployment has not reached yet can remove the
-- authorities of new API servers. They add them again at once.
prune :: FilePath -> FilePath -> FilePath -> IO ()
prune declaration config metrics = do
  result <- trySync $ do
    declared <- either fail pure =<< eitherDecodeFileStrict' declaration
    wanted <- forM (Map.toList (declared :: Map.Map Text [FilePath])) $ \(key, files) -> do
      bundles <- mapM (fmap T.decodeUtf8 . B.readFile) files
      pure (key, Set.fromList (map snd (concatMap certificates bundles)))
    reconcile config wanted
  report metrics result

kubectl :: FilePath -> [String]
kubectl config = ["--kubeconfig", config, "--request-timeout=8s"]

reconcile :: FilePath -> [(Text, Set.Set Text)] -> IO [Outcome]
reconcile config wanted = do
  (code, out) <- readProcessBytes InheritStderr "kubectl" (kubectl config ++ ["get", "configmap", "extension-apiserver-authentication", "--namespace=kube-system", "--ignore-not-found", "-o", "json"])
  unless (code == ExitSuccess) (fail "Cannot read extension-apiserver-authentication")
  if B.null out
    then pure []
    else do
      live <- either fail pure (eitherDecodeStrict' out)
      let fields = case live of
            Object o | Just (Object d) <- KeyMap.lookup "data" o -> d
            _ -> KeyMap.empty
          outcomes = [o | Just o <- map (judge fields) wanted]
          changes = [(key, bundle) | Outcome key (Just bundle) _ <- outcomes]
      unless (null changes) $ do
        let updated = foldr (\(key, bundle) -> KeyMap.insert (Key.fromText key) (String bundle)) fields changes
            object' = case live of
              Object o -> Object (KeyMap.insert "data" (Object updated) o)
              other -> other
        -- The resourceVersion makes the update conditional.
        (status, _, err) <- filterBytes "kubectl" (kubectl config ++ ["replace", "-f", "-"]) (BL.toStrict (encode object'))
        unless (status == ExitSuccess) (fail ("Cannot update extension-apiserver-authentication: " ++ T.unpack (T.decodeUtf8 err)))
        forM_ changes $ \(key, _) ->
          logLine ("Removed authorities that no API server declares from " ++ T.unpack key ++ " of extension-apiserver-authentication")
      pure outcomes

report :: FilePath -> Either SomeException [Outcome] -> IO ()
report metrics result = do
  failed <- case result of
    Left e -> True <$ logLine ("Cannot remove undeclared authorities: " ++ describe e)
    Right _ -> pure False
  let outcomes = either (const []) id result
      lines' =
        [ "# HELP idr_kubernetes_bootstrap_undeclared_authorities Certificates in extension-apiserver-authentication that the API servers do not declare, after the last run.",
          "# TYPE idr_kubernetes_bootstrap_undeclared_authorities gauge"
        ]
          ++ [T.concat ["idr_kubernetes_bootstrap_undeclared_authorities{key=\"", key, "\"} ", T.pack (show n)] | Outcome key _ n <- outcomes]
          ++ [ "# HELP idr_kubernetes_bootstrap_authentication_failed Whether the last removal of undeclared authorities failed.",
               "# TYPE idr_kubernetes_bootstrap_authentication_failed gauge",
               if failed then "idr_kubernetes_bootstrap_authentication_failed 1" else "idr_kubernetes_bootstrap_authentication_failed 0"
             ]
  B.writeFile (metrics ++ ".new") (T.encodeUtf8 (T.unlines lines'))
  renameFile (metrics ++ ".new") metrics
