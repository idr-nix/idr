module Cursor (Store, Cursor (..), store, load, save, remember) where

import Control.Concurrent.MVar
import Control.Exception (bracketOnError, throwIO)
import Control.Monad (unless, void)
import Data.Aeson
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple qualified as Pg
import IDR.Common.File (Durability (Durable), privateFile, readOptionalFile, write)
import IDR.Common.Log (trySync)
import System.FilePath ((</>))
import System.Timeout (timeout)

data Store = Directory FilePath | Database FilePath (MVar (Maybe Pg.Connection))

store :: FilePath -> Maybe FilePath -> IO Store
store path Nothing = pure (Directory path)
store _ (Just file) = Database file <$> newMVar Nothing

-- ntfy uses pgx, whose pool settings are not libpq connection parameters.
connect :: FilePath -> IO Pg.Connection
connect path = do
  raw <- BS.dropWhileEnd (\x -> x == '\r' || x == '\n') <$> BS.readFile path
  let (base, options) = BS.break (== '?') raw
      rawParams = filter (not . BS.isPrefixOf "pool_") (BS.split '&' (BS.drop 1 options))
      -- Unlike pgx, libpq looks under the user's home by default.
      verify = any (`elem` ["sslmode=verify-full", "sslmode=verify-ca"]) rawParams
      params = rawParams ++ ["sslrootcert=/etc/ssl/certs/ca-certificates.crt" | verify && not (any (BS.isPrefixOf "sslrootcert=") rawParams)]
      url = base <> if null params then "" else "?" <> BS.intercalate "&" params
  bracketOnError (Pg.connectPostgreSQL url) Pg.close $ \db -> do
    void $ Pg.execute_ db "CREATE TABLE IF NOT EXISTS idr_ntfy_relay (route text PRIMARY KEY, position text NOT NULL)"
    pure db

-- All routes share a connection. Discard it on failure so the next
-- attempt can follow a primary change without restarting the relay.
withDatabase :: FilePath -> MVar (Maybe Pg.Connection) -> (Pg.Connection -> IO a) -> IO a
withDatabase path slot action = do
  result <- modifyMVar slot $ \conn -> do
    db <- maybe (bounded (connect path)) pure conn
    outcome <- trySync (bounded (action db))
    case outcome of
      Left _ -> Pg.close db >> pure (Nothing, outcome)
      Right _ -> pure (Just db, outcome)
  either throwIO pure result
  where
    bounded run = timeout 15000000 run >>= maybe (fail "Relay database timeout") pure

-- ntfy timestamps count seconds. Replaying from the last second is
-- inclusive, and since=<id> can replay its siblings too.
data Cursor = Cursor {since :: Integer, seen :: Map Text Integer}

instance FromJSON Cursor where
  parseJSON = withObject "cursor" $ \o -> do
    version <- o .: "version"
    unless (version == (1 :: Int)) $ fail "Unsupported cursor version"
    Cursor <$> o .: "since" <*> o .: "seen"

instance ToJSON Cursor where
  toJSON c = object ["version" .= (1 :: Int), "since" .= c.since, "seen" .= c.seen]

-- Live publications can precede cached rows on the same connection.
-- The first keepalive proves that the initial replay has finished.
remember :: Cursor -> Maybe Integer -> Integer -> Text -> Cursor
remember c replay time ident =
  let boundary = if maybe False (time >=) replay then c.since else max c.since (time - 2)
      recent = if boundary == c.since then c.seen else Map.filter (>= boundary) c.seen
   in Cursor boundary (Map.insert ident time recent)

load :: Store -> Text -> Integer -> IO Cursor
load backend route now = do
  raw <- case backend of
    Directory dir -> readOptionalFile (dir </> T.unpack route)
    Database path slot -> withDatabase path slot $ \db -> do
      rows <- Pg.query db "SELECT position FROM idr_ntfy_relay WHERE route = ?" (Pg.Only route)
      case rows of
        [] -> pure Nothing
        [Pg.Only bytes] -> pure (Just bytes)
        _ -> fail "Duplicate relay positions"
  case raw of
    Just bytes -> either fail pure (eitherDecodeStrict' bytes)
    Nothing -> do
      let fresh = Cursor now Map.empty
      save backend route fresh
      pure fresh

save :: Store -> Text -> Cursor -> IO ()
save backend route cursor =
  let bytes = BL.toStrict (encode cursor)
   in case backend of
        Directory dir -> do
          path <- privateFile (dir </> T.unpack route)
          write Durable (Just 0o600) path bytes
        Database path slot -> withDatabase path slot $ \db ->
          void $ Pg.execute db "INSERT INTO idr_ntfy_relay (route, position) VALUES (?,?) ON CONFLICT (route) DO UPDATE SET position = EXCLUDED.position" (route, bytes)
