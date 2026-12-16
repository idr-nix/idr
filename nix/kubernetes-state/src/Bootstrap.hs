{-# LANGUAGE OverloadedStrings #-}

module Bootstrap (bootstrap, stateless, rights, rule, derived) where

import Control.Monad (forM_, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Kinds (Kind (..))
import MAlonzo.Code.Foreign qualified as Kernel
import Plan
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))

-- What the publisher may remove, which also decides its rights.
stateless :: [(Text, Text, Text)]
stateless = [(version, k, plural) | Kind version k plural <- Kernel.kinds]

-- Never removed unless retired.
protected :: [(Text, Text, Text)]
protected = [("v1", "PersistentVolumeClaim", "persistentvolumeclaims"), ("apps/v1", "StatefulSet", "statefulsets"), ("apps/v1", "ReplicaSet", "replicasets")]

-- HorizontalPodAutoscalers of both versions are one resource.
ofKind :: (Text, Text, Text) -> Value -> Bool
ofKind (version, k, _) v = kind v == k && (apiVersion v == version || (k == "HorizontalPodAutoscaler" && apiVersion v == "autoscaling/v1"))

-- Whether the declaration gives the publisher its rights for this object,
-- rather than publisherRules.
derived :: Value -> Bool
derived v = any (`ofKind` v) (stateless ++ protected)

rule :: Text -> [Text] -> [Text] -> [Text] -> Value
rule group plurals verbs names =
  object $
    ["apiGroups" .= [group], "resources" .= plurals, "verbs" .= verbs] ++ ["resourceNames" .= names | not (null names)]

rights :: Scope -> [Value]
rights scope =
  [ rule "" ["configmaps"] ["create"] [], -- admission probe
    rule "apps" ["deployments/scale"] ["patch"] [],
    rule "apps" ["replicasets"] ["list"] [],
    rule "" ["persistentvolumeclaims"] ["list"] []
  ]
    ++ concatMap grants (stateless ++ protected)
    ++ [rule "" ["configmaps"] ["get", "patch"] ["idr-deployment"] | retryToken scope == Just True]
    ++ concat
      [ [ rule "coordination.k8s.io" ["leases"] ["create"] [],
          rule "coordination.k8s.io" ["leases"] ["get", "patch"] ["idr-publisher"],
          rule "idr.io" ["podreplacements"] ["list"] []
        ]
      | any (\v -> apiVersion v == "v1" && kind v == "Pod") (resources scope)
      ]
  where
    grants entry@(version, k, plural) =
      let group = T.dropEnd 1 (fst (T.breakOnEnd "/" version))
          matches = ofKind entry
          declared = map name (filter matches (resources scope))
          retired = map (\v -> txt v ["name"]) (filter matches (retire scope))
          allow = rule group [plural]
       in [allow ["get", "list", "delete"] [] | entry `elem` stateless]
            ++ [allow ["get", "delete"] retired | entry `elem` protected && not (null retired)]
            ++
            -- Kubernetes cannot constrain top-level POST by resourceNames.
            [allow ["create"] [] | not (null declared) && k /= "ConfigMap"]
            -- The publisher can create and delete any object of a stateless
            -- kind already. Names would only make a new object wait for
            -- bootstrap.
            ++ [allow ["patch"] [] | entry `elem` stateless && not (null declared)]
            ++ [allow ["patch", "get"] declared | entry `elem` protected && not (null declared)]

grant :: Text -> Text -> Text -> [Value] -> [Value]
grant ns roleName user rules =
  let group = "rbac.authorization.k8s.io" :: Text
      roleKind = if T.null ns then "ClusterRole" else "Role" :: Text
      meta = object (["name" .= roleName] ++ ["namespace" .= ns | not (T.null ns)])
      resource k fields = object (["apiVersion" .= (group <> "/v1"), "kind" .= k, "metadata" .= meta] ++ fields)
   in [ resource roleKind ["rules" .= rules],
        resource
          (roleKind <> "Binding")
          [ "roleRef" .= object ["apiGroup" .= group, "kind" .= roleKind, "name" .= roleName],
            "subjects" .= [object ["apiGroup" .= group, "kind" .= String "User", "name" .= user]]
          ]
      ]

bootstrap :: FilePath -> FilePath -> FilePath -> IO ()
bootstrap source settings target = do
  plan <- load source
  cfg <- either fail pure =<< eitherDecodeFileStrict' settings
  let publisher = txt cfg ["publisher"]
      bundle docs = object ["apiVersion" .= String "v1", "kind" .= String "List", "items" .= docs]
      maintenance = txt cfg ["maintenance"]
  mapM_ (createDirectoryIfMissing True . (target </>)) ["new", "admission", "access", "maintenance"]
  forM_ (filter (not . T.null . namespace) (scopes plan)) $ \scope -> do
    let ns = namespace scope
        input = at cfg ["namespaces", Key.fromText ns]
        prefix = "idr-state-" <> owner plan <> "." <> ns
        account = grant "" prefix publisher [rule "" ["namespaces"] ["get"] [ns]]
        writer = grant ns prefix publisher (rights scope ++ items (field input "publisherRules"))
        controller (key, rules) =
          let user = Key.toText key
              suffix = T.take 16 (T.pack (show (hash (T.encodeUtf8 user) :: Digest SHA256)))
           in grant ns (prefix <> "." <> suffix) user (items rules)
        controllers = K.toList (obj (field input "controllers"))
        create =
          object
            [ "apiVersion" .= String "v1",
              "kind" .= String "Namespace",
              "metadata"
                .= object
                  [ "name" .= ns,
                    "annotations" .= object ["idr.io/namespace-owner" .= owner plan],
                    "labels" .= object ["pod-security.kubernetes.io/enforce" .= field input "podSecurity"]
                  ]
            ]
        save folder filename doc = BL.writeFile (target </> folder </> filename) (encode doc)
    when (any (\(key, _) -> Key.toText key `elem` [publisher, "", "system:anonymous", "*"]) controllers) (fail "Invalid or duplicate controller username")
    -- kubectl recursively scans .json/.yaml. Keep create-only Namespace
    -- files out of apply operations, even if pointed at the parent.
    save "new" (T.unpack ns) create
    save "admission" (T.unpack ns ++ ".json") (bundle (items (field input "admission")))
    -- Bootstrap adds these grants only next to the policies that limit the
    -- controller to its own annotations. Without an extension, kubectl's
    -- recursive scan passes over them too.
    save "maintenance" (T.unpack ns) (bundle (if T.null maintenance then [] else grant ns (prefix <> ".maintenance") maintenance [rule "apps" ["statefulsets", "daemonsets"] ["patch"] []]))
    save "access" (T.unpack ns ++ ".json") (bundle (account ++ writer ++ concatMap controller controllers))
