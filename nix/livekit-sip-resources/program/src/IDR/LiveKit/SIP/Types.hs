module IDR.LiveKit.SIP.Types where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.MeshValue (thisVersion)

data Action = Keep | Create | Update | Remove | Blocked | Missing
  deriving (Eq, Show)

data Kind = Inbound | Outbound | Dispatch
  deriving (Eq, Ord)

data Resource = Resource Kind Text
  deriving (Eq, Ord)

kindOf :: Resource -> Kind
kindOf (Resource k _) = k

groupName :: Kind -> Key
groupName Inbound = "inboundTrunks"
groupName Outbound = "outboundTrunks"
groupName Dispatch = "dispatchRules"

label :: Resource -> String
label (Resource k name) = Key.toString (groupName k) ++ "." ++ T.unpack name

idField :: Kind -> Key
idField Dispatch = "sip_dispatch_rule_id"
idField _ = "sip_trunk_id"

-- The same three maps appear in the declaration, API inventory and registry.
type Groups a = Map Resource a

groups :: (FromJSON a) => Object -> Parser (Groups a)
groups o = Map.unions <$> traverse group [Inbound, Outbound, Dispatch]
  where
    group k = Map.mapKeysMonotonic (Resource k) <$> o .: groupName k

data Registry = Registry
  { server :: Text,
    ids :: Groups Text,
    pending :: Maybe Text
  }
  deriving (Eq)

instance FromJSON Registry where
  parseJSON = withObject "SIP ownership" $ \o -> do
    thisVersion o
    owned <- groups o
    unless (all (not . T.null) owned && Map.size (byId owned) == Map.size owned) $
      fail "Invalid ID in ownership"
    Registry <$> o .: "url" <*> pure owned <*> o .: "pending"
    where
      byId owned = Map.fromList [((k, ident), name) | (Resource k name, ident) <- Map.toList owned]

instance ToJSON Registry where
  toJSON r =
    object $
      ["version" .= (1 :: Int), "url" .= r.server, "pending" .= r.pending]
        ++ [ groupName k .= Map.fromList [(name, ident) | (Resource kind name, ident) <- Map.toList r.ids, k == kind]
           | k <- [Inbound, Outbound, Dispatch]
           ]

data Mesh = Mesh
  { proposal :: FilePath,
    lease :: FilePath,
    check :: [String]
  }

instance FromJSON Mesh where
  parseJSON = withObject "SIP mesh coordination" $ \o ->
    Mesh <$> o .: "proposal" <*> o .: "lease" <*> o .: "check"

data Settings = Settings
  { url :: Text,
    controller :: String,
    prune :: Bool,
    interval :: Int,
    desired :: FilePath,
    registry :: FilePath,
    mesh :: Maybe Mesh,
    metrics :: Maybe FilePath
  }

instance FromJSON Settings where
  parseJSON = withObject "SIP controller" $ \o -> do
    thisVersion o
    Settings
      <$> o .: "url"
      <*> o .: "controller"
      <*> o .: "prune"
      <*> o .: "interval"
      <*> o .: "desired"
      <*> o .: "registry"
      <*> o .: "mesh"
      <*> o .: "metrics"

field :: (FromJSON a) => Object -> Key -> IO a
field o key = maybe (fail ("Invalid SIP response field " ++ Key.toString key)) pure (parseMaybe (.: key) o)

-- LiveKit chooses IDs, and can supply timestamps independently of any edit.
content :: Kind -> Object -> Object
content k o = foldr KM.delete o [idField k, "created_at", "updated_at"]
