-- The pools of a cluster, which the members keep as the mesh's shared value
-- `rustfs-pools`: who has which place, and who waits for one. RustFS takes a
-- pool as one argument that numbers its members, and knows a pool by that
-- argument for good, so a place never moves and an argument never changes.
module IDR.RustFS.Registry
  ( Member (..),
    State (..),
    Pool (..),
    Registry (..),
    Due (..),
    valueFile,
    clusterFile,
    new,
    stored,
    asValue,
    label,
    host,
    authority,
    places,
    serving,
    placeOf,
    joiner,
    startsWith,
    volumes,
    standalone,
  )
where

import Control.Applicative ((<|>))
import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.List (nub)
import Data.Maybe (catMaybes, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.MeshValue (Stored (..))
import IDR.RustFS.Declaration
import System.FilePath ((</>))

-- An instance by its mesh name, with a hash that tells its machine from
-- the others.
data Member = Member {name :: Text, machine :: Text}
  deriving (Eq, Show)

instance FromJSON Member where
  parseJSON = withObject "member" $ \o -> Member <$> o .: "name" <*> o .: "machine"

instance ToJSON Member where
  toJSON m = object ["name" .= m.name, "machine" .= m.machine]

-- A pool that joins a running cluster is `Joining` until the members are
-- told to start with it, `Committing` until all of them serve it.
data State = Joining | Committing | Active
  deriving (Eq, Show)

instance FromJSON State where
  parseJSON = withText "pool state" $ \case
    "joining" -> pure Joining
    "committing" -> pure Committing
    "active" -> pure Active
    _ -> fail "an unknown pool state"

instance ToJSON State where
  toJSON = \case
    Joining -> "joining"
    Committing -> "committing"
    Active -> "active"

-- The places of a pool in their order. One is empty after an operator
-- retired its member, until another takes it.
data Pool = Pool {members :: [Maybe Member], state :: State}
  deriving (Eq, Show)

instance FromJSON Pool where
  parseJSON = withObject "pool" $ \o -> Pool <$> o .: "members" <*> o .: "state"

instance ToJSON Pool where
  toJSON p = object ["members" .= p.members, "state" .= p.state]

data Registry = Registry
  { -- Members of each pool and drives of each member, as the cluster began.
    members :: Int,
    drives :: Int,
    -- The first member's generated mesh name identifies the cluster even
    -- after every original member has been replaced.
    founder :: Maybe Text,
    pools :: [Pool],
    -- Instances that wait for a place, in the order in which they came.
    pending :: [Member],
    due :: Maybe Due
  }
  deriving (Eq, Show)

-- The number of the pool whose rebalance is due, and the rebalance that
-- RustFS knew last when the pool joined: a later one is the pool's.
data Due = Due {pool :: Int, earlier :: Maybe Text}
  deriving (Eq, Show)

instance FromJSON Due where
  parseJSON = withObject "rebalance" $ \o -> Due <$> o .: "pool" <*> o .:? "earlier"

instance ToJSON Due where
  toJSON d = object (("pool" .= d.pool) : ["earlier" .= run | Just run <- [d.earlier]])

valueFile :: FilePath
valueFile = "rustfs-pools.json"

clusterFile :: Declaration -> FilePath
clusterFile d = d.runtime </> "cluster.json"

new :: Int -> Int -> Registry
new members drives = Registry members drives Nothing [] [] Nothing

parseRegistry :: Value -> Parser Registry
parseRegistry = withObject "RustFS pools" $ \o -> do
  version <- o .: "version"
  unless (version == (1 :: Int)) $ fail "RustFS pools of another version"
  r <- Registry <$> o .: "members" <*> o .: "drives" <*> o .:? "founder" <*> o .: "pools" <*> o .: "pending" <*> o .:? "rebalance"
  let placed = map (.name) (concatMap (catMaybes . (.members)) r.pools)
      whole = all (\p -> length p.members == r.members) r.pools
      -- Only the last pool can be on its way in.
      settled = all ((== Active) . (.state)) (drop 1 (reverse r.pools))
  unless (whole && settled && nub placed == placed) $ fail "invalid RustFS pools"
  pure r {founder = r.founder <|> listToMaybe placed}

-- The stored value with its revision, which a change names.
stored :: ByteString -> Either String (Stored, Registry)
stored bytes = do
  saved <- eitherDecodeStrict' bytes
  (saved,) <$> parseEither parseRegistry saved.value

-- The value as the mesh stores it. Its `aliases` give each place's label
-- to the member that holds it, for the mesh to resolve.
asValue :: Registry -> Value
asValue r =
  object $
    [ "version" .= (1 :: Int),
      "members" .= r.members,
      "drives" .= r.drives,
      "founder" .= r.founder,
      "pools" .= r.pools,
      "pending" .= r.pending,
      "aliases" .= object [Key.fromText l .= m.name | (l, m) <- places r]
    ]
      ++ ["rebalance" .= due | Just due <- [r.due]]

label :: Int -> Int -> Text
label pool place = "p" <> T.pack (show pool) <> "n" <> T.pack (show place)

host :: Declaration -> Text -> Text
host d l = l <> "." <> d.meshId <> ".mesh"

-- Where the member with the label takes requests.
authority :: Declaration -> Text -> Text
authority d l = host d l <> ":" <> T.pack (show d.port)

-- The taken places by their labels.
places :: Registry -> [(Text, Member)]
places r = [(label k i, m) | (k, pool) <- zip [1 ..] r.pools, (i, Just m) <- zip [1 ..] pool.members]

-- The taken places of the pools that serve.
serving :: Registry -> [(Text, Member)]
serving r = [(label k i, m) | (k, pool) <- zip [1 ..] r.pools, pool.state == Active, (i, Just m) <- zip [1 ..] pool.members]

-- The pool and the place of the member with the name.
placeOf :: Registry -> Text -> Maybe (Int, Int, Member)
placeOf r wanted = case [(k, i, m) | (k, pool) <- zip [1 ..] r.pools, (i, Just m) <- zip [1 ..] pool.members, m.name == wanted] of
  found : _ -> Just found
  [] -> Nothing

-- The pool on its way in, with its number.
joiner :: Registry -> Maybe (Int, Pool)
joiner r = case [(k, pool) | (k, pool) <- zip [1 ..] r.pools, pool.state /= Active] of
  found : _ -> Just found
  [] -> Nothing

-- How many pools a member of the numbered pool starts with. A member of
-- the pool on its way in knows it from the start. The others take it up
-- once it is committing: together while they run, each alone when it
-- restarts.
startsWith :: Registry -> Int -> Int
startsWith r own = case joiner r of
  Just (k, pool) | k /= own && pool.state == Joining -> k - 1
  _ -> length r.pools

range :: Int -> Text
range 1 = "1"
range n = "{1..." <> T.pack (show n) <> "}"

path :: Declaration -> Text
path d = T.pack d.drivesDirectory <> "/" <> range d.drives

-- RustFS's arguments for the first pools.
volumes :: Declaration -> Registry -> Int -> [Text]
volumes d r count =
  [ "http://" <> host d ("p" <> T.pack (show k) <> "n" <> range r.members) <> ":" <> T.pack (show d.port) <> path d
  | k <- [1 .. count]
  ]

-- The argument of a service that is no cluster: its own drives.
standalone :: Declaration -> [Text]
standalone d = [path d]
