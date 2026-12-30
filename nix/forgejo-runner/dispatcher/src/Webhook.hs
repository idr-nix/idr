module Webhook (Config (..), listen) where

import Control.Concurrent.Async (race_)
import Control.Concurrent.STM
import Control.Monad (when)
import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac)
import Data.Aeson (FromJSON, decodeStrict', withObject, (.:))
import Data.Aeson.Types (parseMaybe)
import Data.ByteArray (constEq)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString.Char8 qualified as B
import Data.String (fromString)
import Data.Text (Text)
import GHC.Generics (Generic)
import Network.HTTP.Types qualified as HTTP
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp qualified as Warp
import System.Environment (getEnv)
import System.FilePath ((</>))

data Config = Config
  { address :: String,
    port :: Int,
    credentials :: [FilePath],
    idleInterval :: Int
  }
  deriving (Generic, FromJSON)

-- Bound memory before authentication, including for chunked requests.
body :: Wai.Request -> IO (Maybe B.ByteString)
body request = readChunks (1024 * 1024) []
  where
    readChunks remaining chunks = do
      chunk <- Wai.getRequestBodyChunk request
      if B.length chunk > remaining
        then pure Nothing
        else
          if B.null chunk
            then pure (Just (B.concat (reverse chunks)))
            else readChunks (remaining - B.length chunk) (chunk : chunks)

-- No job ID, handle, URL or command is taken from a delivery. The signed
-- fields can only request that the dispatcher re-read its own queue.
receiver :: [B.ByteString] -> [Text] -> TVar Int -> Wai.Application
receiver secrets labels generation request respond
  | Wai.rawPathInfo request /= "/webhook" = reply HTTP.status404
  | Wai.requestMethod request /= "POST" = reply HTTP.status405
  | Just signature <- lookup "X-Forgejo-Signature" headers,
    B.length signature == 64 =
      body request >>= \case
        Nothing -> reply HTTP.status413
        Just bytes
          | not (any (signed bytes signature) secrets) -> reply HTTP.status403
          | Just expected <- status ->
              case decodeStrict' bytes >>= parseMaybe parse of
                Nothing -> reply HTTP.status400
                Just (actual, required :: [Text]) -> do
                  when (actual == expected && not (null required) && all (`elem` labels) required) $
                    atomically $
                      modifyTVar' generation (+ 1)
                  reply HTTP.status204
          | otherwise -> reply HTTP.status204
  | otherwise = reply HTTP.status403
  where
    headers = Wai.requestHeaders request
    reply code = respond (Wai.responseLBS code [] "")
    status = case lookup "X-Forgejo-Event-Type" headers of
      Just "workflow_job_waiting" -> Just ("waiting" :: Text)
      Just "workflow_job_cancelled" -> Just "cancelled"
      _ -> Nothing
    parse = withObject "delivery" $ \o -> do
      job <- o .: "job"
      (,) <$> job .: "status" <*> job .: "runs_on"
    signed bytes signature key =
      let expected = convertToBase Base16 (hmac key bytes :: HMAC SHA256) :: B.ByteString
       in expected `constEq` signature

listen :: Maybe Config -> [Text] -> (TVar Int -> IO ()) -> IO ()
listen config labels dispatch = do
  generation <- newTVarIO 0
  case config of
    Nothing -> dispatch generation
    Just hook -> do
      dir <- getEnv "CREDENTIALS_DIRECTORY"
      secrets <- traverse (fmap (B.dropWhileEnd (`elem` ['\r', '\n'])) . B.readFile . (dir </>)) hook.credentials
      when (null secrets || any B.null secrets) $ fail "Empty Forgejo webhook secret"
      ready <- newEmptyTMVarIO
      connections <- newTVarIO (0 :: Int)
      let settings =
            Warp.setHost (fromString hook.address) $
              Warp.setPort hook.port $
                Warp.setTimeout 10 $
                  Warp.setHTTP2Disabled $
                    Warp.setOnOpen (\_ -> atomically $ modifyTVar' connections (+ 1) >> (<= 32) <$> readTVar connections) $
                      Warp.setOnClose (\_ -> atomically $ modifyTVar' connections (subtract 1)) $
                        Warp.setBeforeMainLoop (atomically (putTMVar ready ())) Warp.defaultSettings
      race_ (Warp.runSettings settings (receiver secrets labels generation)) (atomically (takeTMVar ready) >> dispatch generation)
