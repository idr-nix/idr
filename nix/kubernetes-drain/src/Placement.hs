{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Where the scheduler could put an admitted Pod. Errs towards no: a
-- constraint outside this subset is reported, never assumed to hold.
module Placement (World (nodes, known, pods), observed, feasible, unplaceable, accommodate, sequential, relocated, successive, sameDemand, declaredSelector) where

import API
import Control.Monad (filterM, foldM, guard, unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as K
import Data.Bifunctor (first)
import Data.Foldable (toList)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Protocol (protectedPrefix)
import Text.Read (readMaybe)

-- Nodes that are open and fresh, every node, every Pod, and what runs on
-- each node by its name.
data World = World {nodes, known, pods :: [Value], hosts :: Map Text Host}

-- A node and its active Pods by UID, with what a placement compares. A
-- placement reads these once for each node instead of every Pod, and a
-- relocation changes only the two nodes involved.
data Host = Host {site :: Value, residents :: Map Text Value, spare :: Maybe Demand, taken :: [(Text, Value)], repellents :: [Value]}

observed :: [Value] -> [Value] -> [Value] -> World
observed open every allPods = World open every allPods (Map.fromList [(meta n "name", host n (Map.findWithDefault Map.empty (meta n "name") residing)) | n <- every])
  where
    residing = Map.fromListWith Map.union [(scheduled p, Map.singleton (meta p "uid") p) | p <- allPods, active p, scheduled p /= ""]

host :: Value -> Map Text Value -> Host
host n residents = Host n residents (free here n) (concatMap ports here) (filter (not . null . terms "podAntiAffinity") here)
  where
    here = Map.elems residents

-- The world without this Pod on any node.
vacated :: Text -> World -> World
vacated uid world = world {hosts = Map.map leave world.hosts}
  where
    leave h = if Map.member uid h.residents then host h.site (Map.delete uid h.residents) else h

type Demand = Map Key Integer

array :: Value -> [Key] -> [Value]
array v ks = case at v ks of
  Array xs -> toList xs
  _ -> []

amounts :: Bool -> Value -> Maybe Demand
amounts roundUp = \case
  Null -> Just Map.empty
  Object o -> Map.traverseWithKey (quantity roundUp) (Map.fromList (K.toList o))
  _ -> Nothing

plus, peak :: Demand -> Demand -> Demand
plus = Map.unionWith (+)
peak = Map.unionWith max

-- Regular init containers run one after another, next to the sidecars
-- started before them.
demand :: Value -> Maybe Demand
demand pod = do
  guard (at pod ["status", "resize"] == Null && null (array pod ["spec", "resourceClaims"]))
  regular <- foldr plus Map.empty <$> traverse container (array pod ["spec", "containers"])
  (sidecars, highest) <- foldM start (Map.empty, Map.empty) (array pod ["spec", "initContainers"])
  shared <- amounts True (at pod ["spec", "resources", "requests"])
  overhead <- amounts True (at pod ["spec", "overhead"])
  pure (Map.insert "pods" 1 (plus overhead (Map.union shared (peak highest (plus regular sidecars)))))
  where
    container c = do
      guard (at c ["resources", "claims"] == Null)
      requests <- amounts True (at c ["resources", "requests"])
      limits <- amounts True (at c ["resources", "limits"])
      pure (Map.union requests limits)
    start (running, highest) c = do
      own <- container c
      pure $
        if txt c ["restartPolicy"] == "Always"
          then (plus running own, peak highest (plus running own))
          else (running, peak highest (plus running own))

active :: Value -> Bool
active p = txt p ["status", "phase"] `notElem` ["Succeeded", "Failed"]

-- Nodes that satisfy all constraints of this Pod once the Pod it replaces
-- has stopped.
feasible :: World -> Text -> Value -> Either Text [Value]
feasible world replaced pod = first (\case Unverifiable why -> why; NoPlace why -> why) (placement world replaced pod)

-- Whether no node can take this Pod once the Pod it replaces has stopped.
-- False where the model cannot judge.
unplaceable :: World -> Text -> Value -> Bool
unplaceable world replaced pod = case placement world replaced pod of
  Left (NoPlace _) -> True
  _ -> False

data Infeasible = Unverifiable Text | NoPlace Text

placement :: World -> Text -> Value -> Either Infeasible [Value]
placement world replaced pod = do
  let spec = at pod ["spec"]
      unsupported =
        [ what
        | (present, what) <-
            [ (txt spec ["schedulerName"] `notElem` ["", "default-scheduler"], "a custom scheduler"),
              (field spec "runtimeClassName" /= Null, "a RuntimeClass"),
              (not (null (array spec ["schedulingGates"])), "scheduling gates"),
              (not (null (array spec ["resourceClaims"])), "resource claims"),
              (any ((== "DoNotSchedule") . flip txt ["whenUnsatisfiable"]) (array spec ["topologySpreadConstraints"]), "a required topology spread")
            ],
          present
        ]
  unless (null unsupported) (Left (Unverifiable ("Cannot verify placement with " <> T.intercalate ", " unsupported)))
  needed <- maybe (Left (Unverifiable "Unknown resource requests")) Right (demand pod)
  let place = vacated replaced world
      matching = filter (\n -> satisfies spec n && tolerated spec n) world.nodes
  if null matching then Left (NoPlace "No eligible worker matches the Pod's placement rules") else pure ()
  admits <- first Unverifiable (affine place pod)
  let compatible = filter admits matching
      -- Nothing where the free capacity is unknown, as next to a Pod of
      -- unknown requests.
      room n = case Map.lookup (meta n "name") place.hosts of
        Just h | not (any (`elem` h.taken) (ports pod)) -> fits needed <$> h.spare
        Just _ -> Just False
        Nothing -> Nothing
      roomy = filter ((== Just True) . room) compatible
  if
    | null compatible -> Left ((if founding place pod then Unverifiable else NoPlace) "Pod affinity rules exclude every eligible worker")
    | not (null roomy) -> pure roomy
    | any ((== Nothing) . room) compatible -> Left (Unverifiable "No eligible worker has enough free capacity")
    | otherwise -> Left (NoPlace "No eligible worker has enough free capacity")
  where
    fits needed available = and [n <= Map.findWithDefault 0 k available | (k, n) <- Map.toList needed, n > 0]

-- Whether these Pods fit next to everything that keeps running, largest
-- first. A necessary condition for moving them, for which unknown demands
-- count as one Pod.
accommodate :: World -> [Value] -> Either Text ()
accommodate world moving = go initial (sortOn (Down . size) moving)
  where
    ids = map (`meta` "uid") moving
    staying = filter (\p -> active p && scheduled p /= "" && meta p "uid" `notElem` ids) world.pods
    initial = [(n, room) | n <- world.nodes, Just room <- [free staying n]]
    need p = maybe (Map.singleton "pods" 1) id (demand p)
    size p = Map.findWithDefault 0 "memory" (need p)
    go _ [] = Right ()
    go rooms (p : rest) = case break (\(n, room) -> suits p n && and [a <= Map.findWithDefault 0 k room | (k, a) <- Map.toList (need p), a > 0]) rooms of
      (before, (n, room) : after) -> go (before ++ (n, Map.unionWith (+) room (Map.map negate (need p))) : after) rest
      _ -> Left ("No eligible worker has room for " <> meta p "namespace" <> "/" <> meta p "name")
    suits p n = let spec = at p ["spec"] in satisfies spec n && tolerated spec n

-- Whether each of these Pods has a place once the ones before it have
-- moved, as a drain moves them: the later ones still run where they are.
sequential :: World -> [Value] -> Either Text ()
sequential world = \case
  [] -> Right ()
  p : rest -> do
    targets <- first (\why -> meta p "namespace" <> "/" <> meta p "name" <> ": " <> why) (feasible world (meta p "uid") p)
    case targets of
      n : _ -> sequential (relocated world p n) rest
      [] -> Left ("No place for " <> meta p "namespace" <> "/" <> meta p "name")

-- The world once this Pod runs on that node instead.
relocated :: World -> Value -> Value -> World
relocated world pod node = left {pods = placed : filter ((/= uid) . (`meta` "uid")) world.pods, hosts = Map.adjust arrive (meta node "name") left.hosts}
  where
    uid = meta pod "uid"
    left = vacated uid world
    placed = case pod of
      Object o | Object spec <- at pod ["spec"] -> Object (K.insert "spec" (Object (K.insert "nodeName" (String (meta node "name")) spec)) o)
      _ -> pod
    arrive h
      | active placed =
          h
            { residents = Map.insert uid placed h.residents,
              spare = Map.unionWith (+) <$> h.spare <*> (Map.map negate <$> demand placed),
              taken = ports placed ++ h.taken,
              repellents = [placed | not (null (terms "podAntiAffinity" placed))] ++ h.repellents
            }
      | otherwise = h

-- Whether the controller's next Pod from this template can go where the
-- admitted Pod can, so that judging the one judges the other.
successive :: Value -> Value -> Bool
successive template pod =
  sameDemand template pod
    && all (\k -> unmerged (at template ["spec", k]) == unmerged (at pod ["spec", k])) ["affinity", "topologySpreadConstraints", "runtimeClassName", "schedulingGates", "schedulerName", "hostNetwork"]
    && declaredSelector template pod == declaredSelector template template

-- Without the Pod's own labels, which the API server adds to the selectors of
-- the Pod only, for matchLabelKeys and mismatchLabelKeys.
unmerged :: Value -> Value
unmerged v = case v of
  Array xs -> Array (fmap unmerged xs)
  Object o
    | keys@(_ : _) <- concatMap (\f -> array v [f]) ["matchLabelKeys", "mismatchLabelKeys"],
      Object selector <- field v "labelSelector" ->
        let kept = [e | e <- array v ["labelSelector", "matchExpressions"], field e "key" `notElem` keys]
            bare = K.delete "matchExpressions" selector
         in Object (K.insert "labelSelector" (Object (if null kept then bare else K.insert "matchExpressions" (toJSON kept) bare)) o)
    | otherwise -> Object (fmap unmerged o)
  _ -> v

-- Whether the template asks for what the admitted Pod requests. Admission
-- adds mesh attachments to the Pod only.
sameDemand :: Value -> Value -> Bool
sameDemand template pod = case (own template, own pod) of
  (Just a, Just b) -> a == b
  _ -> False
  where
    own v = Map.filterWithKey (\k _ -> not ("idr.io/" `T.isPrefixOf` Key.toText k)) <$> demand v

-- Admission may add labels that only trusted inventory can set on a Node.
-- Any other difference from the template remains.
declaredSelector :: Value -> Value -> Value
declaredSelector template pod = case at pod ["spec", "nodeSelector"] of
  Object labels | kept <- K.filterWithKey (\k _ -> not (protectedPrefix `T.isPrefixOf` Key.toText k) || at template ["spec", "nodeSelector", k] /= Null) labels, not (K.null kept) -> Object kept
  _ -> Null

free :: [Value] -> Value -> Maybe Demand
free others node = do
  total <- amounts False (at node ["status", "allocatable"])
  used <- traverse demand (filter ((== meta node "name") . scheduled) others)
  pure (foldl (Map.unionWith (+)) total (map (Map.map negate) used))

ports :: Value -> [(Text, Value)]
ports p =
  [ (if txt port ["protocol"] == "" then "TCP" else txt port ["protocol"], field port "hostPort")
  | k <- ["containers", "initContainers"],
    c <- array p ["spec", k],
    port <- array c ["ports"],
    field port "hostPort" `notElem` [Null, Number 0]
  ]

satisfies :: Value -> Value -> Bool
satisfies spec node = selected && affinity
  where
    selected = case at spec ["nodeSelector"] of
      Null -> True
      Object o -> all (\(k, v) -> at node ["metadata", "labels", k] == v) (K.toList o)
      _ -> False
    affinity = case at spec ["affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution"] of
      Null -> True
      required -> any term (array required ["nodeSelectorTerms"])
    term t =
      let labels = array t ["matchExpressions"]
          names = array t ["matchFields"]
       in not (null labels && null names)
            && all (\e -> requirement (at node ["metadata", "labels", Key.fromText (txt e ["key"])]) e) labels
            && all (\e -> txt e ["key"] == "metadata.name" && requirement (String (meta node "name")) e) names

requirement :: Value -> Value -> Bool
requirement value e = case txt e ["operator"] of
  "In" -> value /= Null && value `elem` array e ["values"]
  "NotIn" -> value `notElem` array e ["values"]
  "Exists" -> value /= Null
  "DoesNotExist" -> value == Null
  "Gt" -> compared (>)
  "Lt" -> compared (<)
  _ -> False
  where
    number (String s) = readMaybe @Integer (T.unpack s)
    number _ = Nothing
    compared op = case (number value, mapMaybe number (array e ["values"])) of
      (Just a, [b]) -> a `op` b
      _ -> False

tolerated :: Value -> Value -> Bool
tolerated spec node = all (\t -> txt t ["effect"] == "PreferNoSchedule" || any (covers t) (array spec ["tolerations"])) (array node ["spec", "taints"])
  where
    covers t toleration =
      (txt toleration ["effect"] `elem` ["", txt t ["effect"]])
        && if txt toleration ["operator"] == "Exists"
          then txt toleration ["key"] `elem` ["", txt t ["key"]]
          else txt toleration ["key"] == txt t ["key"] && txt toleration ["value"] == txt t ["value"]

-- Both directions of required anti-affinity, and the Pod's own required
-- affinity, as a test of a node.
affine :: World -> Value -> Either Text (Value -> Bool)
affine world pod = do
  wanted <- traverse (\t -> near t <$> filterM (selects t pod) others) (terms "podAffinity" pod)
  avoided <- traverse (\t -> near t <$> filterM (selects t pod) others) (terms "podAntiAffinity" pod)
  resisted <- traverse (\(p, t) -> (\hit -> near t [p | hit]) <$> selects t p pod) [(p, t) | h <- Map.elems world.hosts, p <- h.repellents, t <- terms "podAntiAffinity" p]
  pure (\n -> all ($ n) wanted && not (any ($ n) avoided) && not (any ($ n) resisted))
  where
    others = inhabitants world
    -- Whether one of these Pods runs in the node's topology domain.
    near t ps =
      let key = Key.fromText (txt t ["topologyKey"])
          domain n = at n ["metadata", "labels", key]
          domains = [domain h.site | name <- Set.toList (Set.fromList (map scheduled ps)), Just h <- [Map.lookup name world.hosts]]
       in \n -> domain n /= Null && domain n `elem` domains

-- Whether the scheduler may place this Pod anywhere as the first of a group
-- with affinity to itself, which `affine` leaves out: the Pod may match all
-- of its required affinity terms, and no other Pod matches them all.
founding :: World -> Value -> Bool
founding world pod =
  not (null wanted)
    && all (\t -> selects t pod pod /= Right False) wanted
    && not (any (\p -> all (\t -> selects t pod p == Right True) wanted) (inhabitants world))
  where
    wanted = terms "podAffinity" pod

inhabitants :: World -> [Value]
inhabitants world = concatMap (Map.elems . (.residents)) (Map.elems world.hosts)

-- Whether the term of the source Pod selects the candidate.
selects :: Value -> Value -> Value -> Either Text Bool
selects t source candidate
  | at t ["namespaceSelector"] `notElem` [Null, object []] = Left "Cannot verify Pod affinity across selected namespaces"
  | otherwise =
      let listed = [n | String n <- array t ["namespaces"]]
          spaces = if null listed && at t ["namespaceSelector"] == Null then [meta source "namespace"] else listed
          inside = at t ["namespaceSelector"] == object [] || meta candidate "namespace" `elem` spaces
       in Right (inside && matches (at t ["labelSelector"]) candidate)

terms :: Key -> Value -> [Value]
terms kind p = array p ["spec", "affinity", kind, "requiredDuringSchedulingIgnoredDuringExecution"]

matches :: Value -> Value -> Bool
matches Null _ = False
matches selector pod = equal && all (\e -> requirement (label (txt e ["key"])) e) (array selector ["matchExpressions"])
  where
    label k = at pod ["metadata", "labels", Key.fromText k]
    equal = case at selector ["matchLabels"] of
      Null -> True
      Object o -> all (\(k, v) -> at pod ["metadata", "labels", k] == v) (K.toList o)
      _ -> False
