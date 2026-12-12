{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}

-- The kernel's types, and the names that the programs put into commands,
-- paths and ceph.conf: each is checked once, where it is read, so that no
-- other text reaches those places.
module IDR.Ceph.Types
  ( Removable (..),
    Closable (..),
    Kept (..),
    Label (..),
    Device (..),
    Lock (..),
    Address,
    parseAddress,
    addressText,
    Name,
    parseName,
    allocatedUuid,
    isAllocated,
    nameText,
    nameString,
    PoolName,
    parsePoolName,
    poolNameText,
    Kind (..),
    kindText,
    Entity,
    entityOf,
    entityText,
  )
where

import Data.Aeson (FromJSON (..), FromJSONKey (..), FromJSONKeyFunction (..), ToJSON (..), ToJSONKey, withText)
import Data.Char (isAsciiLower, isAsciiUpper, isControl, isDigit, isHexDigit)
import Data.Text (Text)
import Data.Text qualified as T

-- Twins of IDR.Ceph.Foreign's types, constructor for constructor.
data Removable = RemovableNone | RemovableCreate | RemovableUpdate | Remove

data Closable = ClosableNone | ClosableCreate | ClosableUpdate | Close

data Kept = KeptNone | KeptCreate | KeptUpdate

data Label = Unlabelled | Own | Unfinished | Foreign

data Device = Format | Adopt | Refuse

data Lock = Take | Held | Wait

-- An IPv6 address, as the mesh gives its workloads.
newtype Address = Address Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON)

parseAddress :: Text -> Maybe Address
parseAddress raw
  | T.length raw >= 2 && T.length raw <= 39 && T.any (== ':') raw && T.all (\c -> isHexDigit c || c == ':') raw = Just (Address (T.toLower raw))
  | otherwise = Nothing

addressText :: Address -> Text
addressText (Address a) = a

instance FromJSON Address where
  parseJSON = withText "IPv6 address" (maybe (fail "not an IPv6 address") pure . parseAddress)

-- A name of a daemon, a pool, a user, an option or the like: letters, digits and
-- `._-/:$`, as Ceph's own names, starting with a letter or digit. It is never
-- an option of a command and never spans lines.
newtype Name = Name Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, ToJSONKey)

parseName :: Text -> Maybe Name
parseName raw = case T.uncons raw of
  Just (first, rest)
    | T.length raw <= 128 && alphanumeric first && T.all (\c -> alphanumeric c || c `elem` ("._-/:$" :: String)) rest -> Just (Name raw)
  _ -> Nothing
  where
    alphanumeric c = isAsciiLower c || isAsciiUpper c || isDigit c

nameText :: Name -> Text
nameText (Name n) = n

nameString :: Name -> String
nameString = T.unpack . nameText

-- A UUIDv8 namespace for OSDs whose auth entry belongs to Ceph. The
-- monitor can distinguish them even after the bootstrap key is retired.
allocatedUuid :: Text -> Text
allocatedUuid randomUuid = "1dce0001-" <> T.take 5 (T.drop 9 randomUuid) <> "8" <> T.drop 15 randomUuid

isAllocated :: Text -> Bool
isAllocated u = T.length u == 36 && allocatedUuid u == u

-- A pool that Ceph made itself, as `.mgr`, under a name that no declared
-- pool has. It reaches a command as one argument, which is no option.
newtype PoolName = PoolName {poolNameText :: Text}
  deriving stock (Eq, Ord, Show)

parsePoolName :: Text -> Maybe PoolName
parsePoolName raw
  | not (T.null raw) && not ("-" `T.isPrefixOf` raw) && not (T.any isControl raw) = Just (PoolName raw)
  | otherwise = Nothing

instance FromJSON PoolName where
  parseJSON = withText "pool name" poolNamed

instance FromJSONKey PoolName where
  fromJSONKey = FromJSONKeyTextParser poolNamed

poolNamed :: (MonadFail m) => Text -> m PoolName
poolNamed raw = maybe (fail ("not the name of a pool: " ++ show raw)) pure (parsePoolName raw)

instance FromJSON Name where
  parseJSON = withText "name" named

instance FromJSONKey Name where
  fromJSONKey = FromJSONKeyTextParser named

named :: (MonadFail m) => Text -> m Name
named raw = maybe (fail ("not a name: " ++ show raw)) pure (parseName raw)

-- The daemons of a cluster's machines: the mirrors replicate RBD images and
-- CephFS snapshots to or from another cluster.
data Kind = Mon | Mgr | Osd | Mds | RbdMirror | CephfsMirror
  deriving stock (Eq, Ord, Show)

kindText :: Kind -> Text
kindText Mon = "mon"
kindText Mgr = "mgr"
kindText Osd = "osd"
kindText Mds = "mds"
kindText RbdMirror = "rbd-mirror"
kindText CephfsMirror = "cephfs-mirror"

instance FromJSON Kind where
  parseJSON = withText "daemon kind" $ \raw -> case raw of
    "mon" -> pure Mon
    "mgr" -> pure Mgr
    "osd" -> pure Osd
    "mds" -> pure Mds
    "rbd-mirror" -> pure RbdMirror
    "cephfs-mirror" -> pure CephfsMirror
    _ -> fail "not a daemon kind"

-- A cephx entity, as `osd.0`. The monitors' own is `mon.`.
newtype Entity = Entity Text
  deriving stock (Eq, Ord, Show)

entityOf :: Kind -> Name -> Entity
entityOf Mon _ = Entity "mon."
-- A mirror is one of the cluster's clients.
entityOf RbdMirror name = Entity ("client.rbd-mirror." <> nameText name)
entityOf CephfsMirror name = Entity ("client.cephfs-mirror." <> nameText name)
entityOf kind name = Entity (kindText kind <> "." <> nameText name)

entityText :: Entity -> Text
entityText (Entity e) = e
