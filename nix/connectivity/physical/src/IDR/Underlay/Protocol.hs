{-# LANGUAGE OverloadedStrings #-}

-- What the underlay service and its clients exchange on the service's unix
-- socket: one JSON object per line. Each carries the complete state, so the
-- last one received is all that counts.
module IDR.Underlay.Protocol (socketPath, Request (..), State (..), sendMessage, withMessages) where

import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Set (Set)
import Data.Text (Text)
import IDR.Common.State (decodeJson)
import IDR.Underlay.Addresses (HostAddresses)
import IDR.Underlay.Probe (Target)
import Network.Socket (Socket)
import Network.Socket.ByteString (recv, sendAll)

socketPath :: FilePath
socketPath = "/run/idr-underlay.sock"

version :: Int
version = 1

versioned :: Object -> Parser ()
versioned o = do
  found <- o .: "version"
  unless (found == version) $ fail ("unsupported version " ++ show (found :: Int))

data Request = Request
  { -- What a healthy target sends back.
    payload :: Text,
    -- For each destination, its addresses in order of preference.
    targets :: [[Target]],
    -- The unhealthy targets that the client knows of. Only the first request
    -- of a connection counts: probing continues from there.
    unhealthy :: Set Target
  }
  deriving (Eq)

instance ToJSON Request where
  toJSON r = object ["version" .= version, "payload" .= payload r, "targets" .= targets r, "unhealthy" .= unhealthy r]

instance FromJSON Request where
  parseJSON = withObject "underlay request" $ \o ->
    versioned o *> (Request <$> o .: "payload" <*> o .: "targets" <*> o .: "unhealthy")

data State = State
  { addresses :: HostAddresses,
    -- The client's targets that do not answer.
    failing :: Set Target
  }
  deriving (Eq)

instance ToJSON State where
  toJSON s = object ["version" .= version, "addresses" .= addresses s, "unhealthy" .= failing s]

instance FromJSON State where
  parseJSON = withObject "underlay state" $ \o ->
    versioned o *> (State <$> o .: "addresses" <*> o .: "unhealthy")

sendMessage :: (ToJSON a) => Socket -> a -> IO ()
sendMessage sock message = sendAll sock (BL.toStrict (encode message) <> "\n")

-- Bounds what one connection can hold in memory.
maxMessageBytes :: Int
maxMessageBytes = 16 * 1024 * 1024

-- Gives the action a reader of the next message. It fails at the end of the
-- stream.
withMessages :: (FromJSON a) => Socket -> (IO a -> IO b) -> IO b
withMessages sock use = do
  rest <- newIORef B.empty
  let next = do
        buffered <- readIORef rest
        line <- complete [] 0 buffered
        decodeJson "underlay message" line
      complete :: [ByteString] -> Int -> ByteString -> IO ByteString
      complete earlier size chunk = case B.break (== '\n') chunk of
        (end, following) | Just (_, others) <- B.uncons following -> do
          writeIORef rest others
          pure (B.concat (reverse (end : earlier)))
        _ -> do
          let size' = size + B.length chunk
          when (size' > maxMessageBytes) $ fail "the underlay message is too long"
          received <- recv sock 65536
          when (B.null received) $ fail "the underlay connection ended"
          complete (chunk : earlier) size' received
  use next
