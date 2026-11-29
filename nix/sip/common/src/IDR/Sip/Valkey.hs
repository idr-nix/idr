-- Commands to the gateway's Valkey, each on a connection of its own.
module IDR.Sip.Valkey
  ( Reply (..),
    valkey,
    text,
  )
where

import Data.ByteString (ByteString)
import Database.Redis qualified as Redis
import IDR.Common.Log (trySync)
import System.Timeout (timeout)

data Reply = Status ByteString | Failure ByteString | Number Integer | Bulk (Maybe ByteString) | Many [Reply]
  deriving (Eq)

-- The reply to a command on a database, or nothing when Valkey does not
-- answer within five seconds, or does not select the database: the command
-- goes only to the database that it is for.
valkey :: Int -> [ByteString] -> IO (Maybe Reply)
valkey database arguments = do
  answered <- timeout 5000000 . trySync . Redis.withConnect at $ \connection -> Redis.runRedis connection (Redis.sendRequest arguments)
  pure $ case answered of
    Just (Right (Right found)) -> Just (reply found)
    Just (Right (Left refused)) -> Just (reply refused)
    _ -> Nothing
  where
    at = Redis.defaultConnectInfo {Redis.connectHost = "127.0.0.1", Redis.connectPort = Redis.PortNumber 6379, Redis.connectDatabase = toInteger database, Redis.connectTimeout = Just 5}

reply :: Redis.Reply -> Reply
reply = \case
  Redis.SingleLine line -> Status line
  Redis.Error failure -> Failure failure
  Redis.Integer number -> Number number
  Redis.Bulk value -> Bulk value
  Redis.MultiBulk items -> Many (maybe [] (map reply) items)

-- A reply's text, of a status or a value.
text :: Reply -> Maybe ByteString
text (Status line) = Just line
text (Bulk value) = value
text _ = Nothing
