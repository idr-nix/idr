module Api (Api, Login, Counters, newCounters, counts, withAccount, request, write) where

import Control.Applicative ((<|>))
import Control.Exception (bracket)
import Control.Monad (forM_, unless, when)
import Data.Aeson (FromJSON (..), Object, Value, eitherDecodeStrict', encode, withObject, (.:), (.:?))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text.Encoding qualified as T
import Foreign (Ptr, alloca, nullPtr, peek)
import Foreign.C
import System.FilePath ((</>))

data Options

data Connection

data Message

foreign import ccall "natsStatus_GetText" statusText :: CInt -> IO CString

foreign import ccall "natsOptions_Create" new :: Ptr (Ptr Options) -> IO CInt

foreign import ccall "natsOptions_Destroy" freeOptions :: Ptr Options -> IO ()

foreign import ccall "natsOptions_SetURL" setUrl :: Ptr Options -> CString -> IO CInt

foreign import ccall "natsOptions_SetAllowReconnect" reconnect :: Ptr Options -> CBool -> IO CInt

foreign import ccall "natsOptions_SetCustomInboxPrefix" inbox :: Ptr Options -> CString -> IO CInt

foreign import ccall "natsOptions_SetUserInfo" userInfo :: Ptr Options -> CString -> CString -> IO CInt

foreign import ccall "natsOptions_SetToken" setToken :: Ptr Options -> CString -> IO CInt

foreign import ccall "natsOptions_SetUserCredentialsFromFiles" userCredentials :: Ptr Options -> CString -> CString -> IO CInt

foreign import ccall "natsOptions_SetSecure" secure :: Ptr Options -> CBool -> IO CInt

foreign import ccall "natsOptions_TLSHandshakeFirst" tlsFirst :: Ptr Options -> IO CInt

foreign import ccall "natsOptions_LoadCATrustedCertificates" ca :: Ptr Options -> CString -> IO CInt

foreign import ccall "natsOptions_LoadCertificatesChain" certificates :: Ptr Options -> CString -> CString -> IO CInt

foreign import ccall "natsOptions_SetExpectedHostname" host :: Ptr Options -> CString -> IO CInt

foreign import ccall "natsConnection_Connect" connect :: Ptr (Ptr Connection) -> Ptr Options -> IO CInt

foreign import ccall "natsConnection_Destroy" disconnect :: Ptr Connection -> IO ()

foreign import ccall "natsConnection_RequestString" send :: Ptr (Ptr Message) -> Ptr Connection -> CString -> CString -> Int64 -> IO CInt

foreign import ccall "natsMsg_Destroy" destroy :: Ptr Message -> IO ()

foreign import ccall "natsMsg_GetData" content :: Ptr Message -> IO CString

foreign import ccall "natsMsg_GetDataLength" size :: Ptr Message -> IO CInt

data Auth = Anonymous | Password Text FilePath | Token FilePath | Credentials FilePath

data TLS = TLS FilePath (Maybe String) (Maybe (FilePath, FilePath)) Bool

data Login = Login Auth (Maybe TLS)

instance FromJSON Login where
  parseJSON = withObject "NATS account" $ \o -> do
    auth <-
      (,,,) <$> o .:? "user" <*> o .:? "password" <*> o .:? "token" <*> o .:? "credentials" >>= \case
        (Nothing, Nothing, Nothing, Nothing) -> pure Anonymous
        (Just user, Just password, Nothing, Nothing) -> pure (Password user password)
        (Nothing, Nothing, Just file, Nothing) -> pure (Token file)
        (Nothing, Nothing, Nothing, Just file) -> pure (Credentials file)
        _ -> fail "Set user and password together, a token, or a credentials file"
    tls <- o .:? "tls" >>= traverse (\t -> TLS <$> t .: "caFile" <*> t .:? "serverName" <*> t .:? "certificate" <*> t .: "handshakeFirst")
    pure (Login auth tls)

checked :: IO CInt -> IO ()
checked action = do
  code <- action
  unless (code == 0) (statusText code >>= peekCString >>= fail)

-- libnats returns an owned pointer only on success.
acquire :: (Ptr (Ptr a) -> IO CInt) -> IO (Ptr a)
acquire create = alloca $ \out -> checked (create out) >> peek out

data Counters = Counters (IORef Int) (IORef Int)

newCounters :: IO Counters
newCounters = Counters <$> newIORef 0 <*> newIORef 0

counts :: Counters -> IO (Int, Int)
counts (Counters requests writes) = (,) <$> readIORef requests <*> readIORef writes

data Api = Api (Ptr Connection) (IO ()) Counters

withAccount :: String -> FilePath -> Counters -> IO () -> Login -> (Api -> IO a) -> IO a
withAccount url directory counters guardWrite (Login auth tls) run =
  bracket (acquire new) freeOptions $ \options -> do
    let fromFile name = withCString (directory </> name)
        secret name use = do
          raw <- BS.readFile (directory </> name)
          let bytes = fromMaybe raw (BS.stripSuffix "\r\n" raw <|> BS.stripSuffix "\n" raw)
          when (BS.null bytes || BS.elem 0 bytes) $ fail "Empty or invalid NATS credential"
          BS.useAsCString bytes use
    checked $ withCString url (setUrl options)
    checked $ withCString "_INBOX.provision" (inbox options)
    -- Never queue writes for delivery after the mesh lease has expired.
    checked $ reconnect options 0
    case auth of
      Password user file -> checked $ BS.useAsCString (T.encodeUtf8 user) $ \u -> secret file (userInfo options u)
      Token file -> checked $ secret file (setToken options)
      Credentials file -> checked $ fromFile file (\c -> userCredentials options c nullPtr)
      Anonymous -> pure ()
    forM_ tls $ \(TLS roots hostname chain first) -> do
      checked $ secure options 1
      when first $ checked (tlsFirst options)
      checked $ withCString roots (ca options)
      forM_ hostname $ \name -> checked $ withCString name (host options)
      forM_ chain $ \(cert, key) -> checked $ fromFile cert $ \c -> fromFile key (certificates options c)
    bracket (acquire (\out -> connect out options)) disconnect $ \conn ->
      run (Api conn guardWrite counters)

request :: Api -> Text -> Value -> IO Object
request (Api conn _ (Counters requests _)) subject body =
  BS.useAsCString (T.encodeUtf8 subject) $ \topic ->
    BS.useAsCString (BL.toStrict (encode body)) $ \payload -> do
      modifyIORef' requests (+ 1)
      let receive out = send out conn topic payload 5000
      bracket (acquire receive) destroy $ \message -> do
        buffer <- content message
        len <- size message
        bytes <- BS.packCStringLen (buffer, fromIntegral len)
        either fail pure (eitherDecodeStrict' bytes)

write :: Api -> Text -> Value -> IO Object
write api@(Api _ guardWrite (Counters _ writes)) subject body = do
  guardWrite
  modifyIORef' writes (+ 1)
  request api subject body
