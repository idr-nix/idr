module Resources (Resources, apply) where

import Api qualified
import Control.Exception (Exception, throwIO, try)
import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString qualified as BS
import Data.Either (lefts)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Vector qualified as V

data Mode = Observe | Create | Reconcile deriving (Eq)

data Kind = Streams | Consumers Text

data Resource = Resource Mode Object

type Group = Map Text Resource

data Resources = Resources Group (Map Text Group)

validName :: Text -> Parser ()
validName name =
  when (T.null name || BS.length (T.encodeUtf8 name) > 255 || T.any (`elem` (" \t\r\n\f.*>\\/\0" :: String)) name) $
    fail ("Invalid JetStream name " <> show name)

identifier :: Kind -> Key
identifier Streams = "name"
identifier (Consumers _) = "durable_name"

-- JetStream normalises these limits before returning INFO.
canonical :: Kind -> Key -> Value -> Value
canonical Streams "num_replicas" (Number 0) = Number 1
canonical Streams key (Number 0)
  | key `elem` ["max_msgs", "max_bytes", "max_msg_size", "max_msgs_per_subject", "max_consumers"] = Number (-1)
canonical (Consumers _) "max_deliver" (Number 0) = Number (-1)
canonical _ _ value = value

group :: Kind -> Map Text Object -> Parser Group
group kind = Map.traverseWithKey $ \name declaration -> do
  validName name
  mode <-
    declaration .: "mode" >>= \case
      String "observe" -> pure Observe
      String "create" -> pure Create
      String "reconcile" -> pure Reconcile
      _ -> fail "Unknown JetStream provisioning mode"
  settings <- declaration .: "settings"
  forM_ (case kind of Streams -> ["name"]; Consumers _ -> ["name", "durable_name"]) $ \key ->
    forM_ (KM.lookup key settings) $ \value ->
      unless (value == String name) $ fail ("Conflicting JetStream name for " <> T.unpack name)
  forM_ (KM.lookup "description" settings) $ withText "description" (const (pure ()))
  forM_ (KM.lookup "metadata" settings) $ \value -> do
    entries <- parseJSON value :: Parser (Map Text Text)
    when (any (`Map.member` entries) ["_nats.level", "_nats.req.level", "_nats.ver"]) $
      fail "JetStream version metadata is managed by NATS"
  pure (Resource mode (KM.insert (identifier kind) (String name) (KM.mapWithKey (canonical kind) settings)))

instance FromJSON Resources where
  parseJSON = withObject "JetStream resources" $ \o -> do
    streams <- o .: "streams" >>= group Streams
    consumers <- o .: "consumers" >>= Map.traverseWithKey (\name cs -> validName name >> group (Consumers name) cs)
    pure (Resources streams consumers)

-- The server supplies defaults and omits zero-valued optional fields.
matches :: Value -> Maybe Value -> Bool
matches (Object wanted) (Just (Object actual)) = KM.null (differences wanted actual)
matches (Array wanted) (Just (Array actual)) =
  V.length wanted == V.length actual && V.and (V.zipWith (\w a -> matches w (Just a)) wanted actual)
matches wanted Nothing = wanted `elem` [Null, Bool False, Number 0, String "", Object mempty, Array mempty]
matches wanted (Just actual) = wanted == actual

differences :: Object -> Object -> Object
differences wanted actual = KM.filterWithKey different wanted
  where
    different "metadata" (Object entries) = case KM.lookup "metadata" actual of
      Just (Object live) -> KM.union entries live /= live
      _ -> not (KM.null entries)
    different key value = not (matches value (KM.lookup key actual))

newtype Drift = Drift Text deriving (Show)

instance Exception Drift

checked :: Text -> Object -> IO Object
checked subject reply = case KM.lookup "error" reply of
  Nothing -> pure reply
  Just err -> throwIO (Drift (subject <> " failed " <> T.pack (show err)))

-- LIST is a fast path for unchanged groups. A short or changing page
-- cannot prove absence. Check INFO immediately before any write.
pending :: Api.Api -> Kind -> Group -> IO Group
pending api kind = page 0
  where
    (subject, key) = case kind of
      Streams -> ("$JS.API.STREAM.LIST", "streams")
      Consumers stream -> ("$JS.API.CONSUMER.LIST." <> stream, "consumers")
    page :: Int -> Group -> IO Group
    page offset items
      | Map.size items <= 8 = pure items
      | otherwise = do
          reply <- Api.request api subject (object ["offset" .= offset]) >>= checked subject
          (total, limit, missing, configs) <- either fail pure $ flip parseEither reply $ \o ->
            (,,,)
              <$> o .: "total"
              <*> o .: "limit"
              <*> o .:? "missing" .!= ([] :: [Text])
              <*> (o .:? key .!= [] >>= mapM (.: "config"))
          let seen acc live = case KM.lookup (identifier kind) live of
                Just (String name)
                  | name `notElem` missing ->
                      Map.update (\r@(Resource _ settings) -> if KM.null (differences settings live) then Nothing else Just r) name acc
                _ -> acc
              remaining = foldl' seen items configs
          if limit > 0 && offset + limit < total && total <= limit * Map.size remaining
            then page (offset + limit) remaining
            else pure remaining

sync :: Api.Api -> Kind -> Text -> Resource -> IO ()
sync api kind name (Resource mode settings) = do
  let (subject, notFound) = case kind of
        Streams -> ("$JS.API.STREAM.INFO." <> name, Number 10059)
        Consumers stream -> ("$JS.API.CONSUMER.INFO." <> stream <> "." <> name, Number 10014)
      drift reason = throwIO (Drift ("JetStream configuration drift for " <> subject <> " " <> reason))
      write creating config = do
        -- Even metadata updates reset the starting sequence of sourcing consumers.
        when (KM.lookup "sourcing" config == Just (Bool True)) $ drift "cannot modify a sourcing consumer"
        let (target, body) = case kind of
              Streams -> (if creating then "$JS.API.STREAM.CREATE." <> name else "$JS.API.STREAM.UPDATE." <> name, Object config)
              -- Omitting action allows the consumer CREATE endpoint to overwrite a concurrent creation.
              Consumers stream ->
                ( "$JS.API.CONSUMER.CREATE." <> stream <> "." <> name,
                  object ["stream_name" .= stream, "config" .= config, "action" .= String (if creating then "create" else "update")]
                )
        result <- Api.write api target body >>= checked target
        live <- readConfig result
        let changes = differences settings live
        unless (KM.null changes) (report changes)
      readConfig = either fail pure . parseEither (.: "config")
      report changes = drift ("in " <> T.intercalate ", " (map Key.toText (KM.keys changes)))
  reply <- Api.request api subject (object [])
  case KM.lookup "error" reply of
    Just (Object err)
      | KM.lookup "err_code" err == Just notFound ->
          if mode == Observe then drift "missing" else write True settings
    _ -> do
      live <- checked subject reply >>= readConfig
      let changes = differences settings live
          merge (Object desired) (Object current) = Object (KM.union desired current)
          merge desired _ = desired
      unless (KM.null changes) $
        if mode == Reconcile && all (`elem` ["description", "metadata"]) (KM.keys changes)
          -- UPDATE replaces the configuration. Keep all other fields from INFO.
          then do
            let required = case kind of
                  Streams -> ["retention", "storage", "num_replicas", "max_msgs", "max_bytes", "max_age", "max_msgs_per_subject", "discard"]
                  Consumers _ -> ["deliver_policy", "ack_policy", "replay_policy"]
            unless (all (`KM.member` live) required) $ drift "incomplete INFO response"
            write False (KM.unionWith merge changes live)
          else report changes

apply :: Api.Api -> Resources -> IO ()
apply api (Resources streams consumers) = do
  let groups = (Streams, streams) : [(Consumers stream, cs) | (stream, cs) <- Map.toList consumers]
  failures <- forM groups $ \(kind, wanted) -> do
    items <- pending api kind wanted
    lefts <$> mapM (try . uncurry (sync api kind)) (Map.toList items)
  let messages = [msg | Drift msg <- concat failures]
  unless (null messages) $ fail (T.unpack (T.unlines messages))
