{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE MultiWayIf #-}

-- | OpenSSL's client side of DTLS and TLS over memory: the caller carries the
-- datagrams or the stream, also over a socket that it shares. No Haskell
-- package has DTLS.
module IDR.Connectivity.Turn.Secure
  ( Carrier (..),
    Session,
    connect,
    encrypt,
    decrypt,
    finish,
  )
where

import Control.Concurrent (rtsSupportsBoundThreads, runInBoundThread)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (bracket, throwIO)
import Control.Monad (unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word64)
import Foreign.C (CChar, CInt (..), CLong (..), CString, CUInt (..), CULong (..), peekCString, withCString)
import Foreign.C.ConstPtr (ConstPtr (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrBytes, newForeignPtr, withForeignPtr)
import Foreign.Marshal (allocaArray, peekArray)
import Foreign.Ptr (FunPtr, Ptr, nullPtr)
import IDR.Connectivity.Turn.Types (Server (..), TurnError (..))
import System.Timeout (timeout)

data Carrier = Datagrams | Stream
  deriving stock (Eq)

data {-# CTYPE "openssl/ssl.h" "SSL_CTX" #-} Context

data {-# CTYPE "openssl/ssl.h" "SSL" #-} Ssl

data {-# CTYPE "openssl/bio.h" "BIO" #-} Bio

data {-# CTYPE "const SSL_METHOD" #-} Protocol

data {-# CTYPE "const BIO_METHOD" #-} BioMethod

foreign import capi unsafe "openssl/ssl.h DTLS_client_method" dtlsClientMethod :: IO (Ptr Protocol)

foreign import capi unsafe "openssl/ssl.h TLS_client_method" tlsClientMethod :: IO (Ptr Protocol)

foreign import capi unsafe "openssl/ssl.h SSL_CTX_new" contextNew :: Ptr Protocol -> IO (Ptr Context)

foreign import capi unsafe "openssl/ssl.h SSL_CTX_free" contextFree :: Ptr Context -> IO ()

foreign import capi unsafe "openssl/ssl.h SSL_CTX_set_min_proto_version" contextSetMinimum :: Ptr Context -> CInt -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_CTX_set_cipher_list" contextSetCiphers :: Ptr Context -> CString -> IO CInt

foreign import capi safe "openssl/ssl.h SSL_CTX_load_verify_file" contextLoadAuthorities :: Ptr Context -> CString -> IO CInt

foreign import capi safe "openssl/ssl.h SSL_CTX_set_default_verify_paths" contextDefaultAuthorities :: Ptr Context -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_new" sslNew :: Ptr Context -> IO (Ptr Ssl)

foreign import ccall unsafe "openssl/ssl.h &SSL_free" sslFree :: FunPtr (Ptr Ssl -> IO ())

foreign import capi unsafe "openssl/ssl.h SSL_set_verify" sslSetVerify :: Ptr Ssl -> CInt -> Ptr () -> IO ()

foreign import capi unsafe "openssl/ssl.h SSL_set1_host" sslSetHost :: Ptr Ssl -> CString -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_set_hostflags" sslSetHostFlags :: Ptr Ssl -> CUInt -> IO ()

foreign import capi unsafe "openssl/ssl.h SSL_set_tlsext_host_name" sslSetServerName :: Ptr Ssl -> CString -> IO CLong

foreign import capi unsafe "openssl/ssl.h SSL_set_options" sslSetOptions :: Ptr Ssl -> Word64 -> IO Word64

foreign import capi unsafe "openssl/ssl.h SSL_set_mtu" sslSetMtu :: Ptr Ssl -> CLong -> IO CLong

foreign import capi unsafe "openssl/ssl.h SSL_set_bio" sslSetBio :: Ptr Ssl -> Ptr Bio -> Ptr Bio -> IO ()

foreign import capi unsafe "openssl/ssl.h SSL_get_rbio" sslInput :: Ptr Ssl -> IO (Ptr Bio)

foreign import capi unsafe "openssl/ssl.h SSL_get_wbio" sslOutput :: Ptr Ssl -> IO (Ptr Bio)

foreign import capi safe "openssl/ssl.h SSL_connect" sslConnect :: Ptr Ssl -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_want" sslWant :: Ptr Ssl -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_read" sslRead :: Ptr Ssl -> Ptr CChar -> CInt -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_write" sslWrite :: Ptr Ssl -> Ptr CChar -> CInt -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_shutdown" sslShutdown :: Ptr Ssl -> IO CInt

foreign import capi unsafe "openssl/ssl.h SSL_get_verify_result" sslVerifyResult :: Ptr Ssl -> IO CLong

foreign import capi unsafe "openssl/ssl.h DTLSv1_get_timeout" dtlsTimeout :: Ptr Ssl -> Ptr CLong -> IO CLong

foreign import capi unsafe "openssl/ssl.h DTLSv1_handle_timeout" dtlsHandleTimeout :: Ptr Ssl -> IO CLong

foreign import capi unsafe "openssl/bio.h BIO_s_dgram_mem" datagramMemory :: IO (Ptr BioMethod)

foreign import capi unsafe "openssl/bio.h BIO_s_mem" streamMemory :: IO (Ptr BioMethod)

foreign import capi unsafe "openssl/bio.h BIO_new" bioNew :: Ptr BioMethod -> IO (Ptr Bio)

foreign import capi unsafe "openssl/bio.h BIO_read" bioRead :: Ptr Bio -> Ptr CChar -> CInt -> IO CInt

foreign import capi unsafe "openssl/bio.h BIO_write" bioWrite :: Ptr Bio -> Ptr CChar -> CInt -> IO CInt

foreign import capi unsafe "openssl/bio.h BIO_pending" bioPending :: Ptr Bio -> IO CInt

foreign import capi unsafe "openssl/err.h ERR_clear_error" errClear :: IO ()

foreign import capi unsafe "openssl/err.h ERR_get_error" errGet :: IO CULong

foreign import capi unsafe "openssl/err.h ERR_reason_error_string" errReason :: CULong -> IO (ConstPtr CChar)

foreign import capi unsafe "openssl/x509_vfy.h X509_verify_cert_error_string" verifyReason :: CLong -> IO (ConstPtr CChar)

foreign import capi "openssl/ssl.h value SSL_VERIFY_PEER" verifyPeer :: CInt

foreign import capi "openssl/ssl.h value SSL_READING" wantsInput :: CInt

foreign import capi "openssl/ssl.h value TLS1_2_VERSION" tls12 :: CInt

foreign import capi "openssl/ssl.h value DTLS1_2_VERSION" dtls12 :: CInt

foreign import capi "openssl/ssl.h value SSL_OP_NO_QUERY_MTU" noQueryMtu :: Word64

foreign import capi "openssl/ssl.h value SSL_OP_NO_RENEGOTIATION" noRenegotiation :: Word64

foreign import capi "openssl/x509v3.h value X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS" noPartialWildcards :: CUInt

data Session = Session
  { ssl :: ForeignPtr Ssl,
    -- | Holds a record or a datagram of a record at most.
    buffer :: ForeignPtr CChar,
    lock :: MVar ()
  }

bufferSize :: Int
bufferSize = 17 * 1024

create :: Carrier -> Server -> IO Session
create carrier server = bracket newContext contextFree $ \context -> do
  accept "the minimum version" $ contextSetMinimum context (if datagrams then dtls12 else tls12)
  -- AEAD ciphers with forward secrecy, whose size `overhead` counts.
  accept "the ciphers" $ BS.useAsCString "ECDHE+AESGCM:ECDHE+CHACHA20" (contextSetCiphers context)
  accept "the certificate authorities" $ case server.certificateAuthority of
    Just file -> withCString file (contextLoadAuthorities context)
    Nothing -> contextDefaultAuthorities context
  ssl <- newForeignPtr sslFree =<< required (sslNew context)
  withForeignPtr ssl $ \s -> do
    sslSetVerify s verifyPeer nullPtr
    sslSetHostFlags s noPartialWildcards
    BS.useAsCString server.domain $ \name -> do
      accept "the domain" $ sslSetHost s name
      accept "the domain" $ fromIntegral <$> sslSetServerName s name
    void (sslSetOptions s (if datagrams then noRenegotiation + noQueryMtu else noRenegotiation))
    -- For the handshake's own datagrams: a size that every path carries.
    when datagrams $ void (sslSetMtu s 1200)
    memory <- if datagrams then datagramMemory else streamMemory
    input <- required (bioNew memory)
    output <- required (bioNew memory)
    sslSetBio s input output
  Session ssl <$> mallocForeignPtrBytes bufferSize <*> newMVar ()
  where
    datagrams = carrier == Datagrams
    newContext = required (contextNew =<< if datagrams then dtlsClientMethod else tlsClientMethod)

accept :: String -> IO CInt -> IO ()
accept what set = set >>= \result -> when (result /= 1) $ throwIO (Untrusted ("OpenSSL does not take " ++ what))

required :: IO (Ptr a) -> IO (Ptr a)
required new = new >>= \pointer -> if pointer == nullPtr then throwIO (Untrusted "OpenSSL cannot allocate") else pure pointer

locked :: Session -> (Ptr Ssl -> Ptr CChar -> IO a) -> IO a
locked session action = withMVar session.lock $ \() -> withForeignPtr session.ssl $ \s -> withForeignPtr session.buffer (action s)

-- | Connects and verifies the server's certificate for its domain. An
-- interrupted `receive` must lose no datagram: DTLS's timers interrupt it.
connect :: Carrier -> Server -> (ByteString -> IO ()) -> IO ByteString -> IO Session
connect carrier server send receive = do
  session <- create carrier server
  let step = do
        (outcome, records) <- locked session $ \s buffer -> (,) <$> handshake s <*> drain s buffer
        mapM_ send records
        case outcome of
          Left reason -> throwIO (Untrusted reason)
          Right True -> pure session
          Right False -> listen
      listen = do
        limit <- if carrier == Datagrams then locked session (\s _ -> remaining s) else pure Nothing
        maybe (Just <$> receive) (`timeout` receive) limit >>= \case
          Just input -> do
            when (carrier == Stream && BS.null input) $ throwIO Lost
            locked session $ \s _ -> feed s input
          Nothing -> void $ locked session (\s _ -> dtlsHandleTimeout s)
        step
  step
  where
    remaining s = allocaArray 2 $ \pointer ->
      dtlsTimeout s pointer >>= \case
        1 -> do
          time <- peekArray 2 pointer
          case map fromIntegral time of
            [seconds, micros] -> pure (Just (seconds * 1000000 + micros))
            _ -> pure Nothing
        _ -> pure Nothing

-- | Whether the handshake is complete, or why it failed. OpenSSL keeps the
-- reasons per system thread.
handshake :: Ptr Ssl -> IO (Either String Bool)
handshake s = (if rtsSupportsBoundThreads then runInBoundThread else id) $ do
  errClear
  result <- sslConnect s
  want <- sslWant s
  if
    | result == 1 -> pure (Right True)
    | want == wantsInput -> pure (Right False)
    | otherwise -> do
        verified <- sslVerifyResult s
        reason <- if verified /= 0 then verifyReason verified else errGet >>= errReason
        errClear
        Left <$> if unConstPtr reason == nullPtr then pure "the handshake failed" else peekCString (unConstPtr reason)

feed :: Ptr Ssl -> ByteString -> IO ()
feed s input = unless (BS.null input) $ do
  bio <- sslInput s
  void $ unsafeUseAsCStringLen input $ \(pointer, size) -> bioWrite bio pointer (fromIntegral size)

-- | The records that wait to be sent: a datagram each, or parts of the stream.
drain :: Ptr Ssl -> Ptr CChar -> IO [ByteString]
drain s buffer = sslOutput s >>= \bio -> whilePositive (bioRead bio buffer (fromIntegral bufferSize)) (taken buffer)

taken :: Ptr CChar -> CInt -> IO ByteString
taken buffer size = BS.packCStringLen (buffer, fromIntegral size)

whilePositive :: IO CInt -> (CInt -> IO a) -> IO [a]
whilePositive next use =
  next >>= \size -> if size > 0 then (:) <$> use size <*> whilePositive next use else pure []

-- | The records that carry the content, in the order to send them in. Without
-- content, only what OpenSSL has to send itself.
encrypt :: Session -> ByteString -> IO [ByteString]
encrypt session content = locked session $ \s buffer -> do
  unless (BS.null content) $ do
    written <- unsafeUseAsCStringLen content $ \(pointer, size) -> sslWrite s pointer (fromIntegral size)
    when (written <= 0) $ throwIO Lost
  drain s buffer

-- | The contents of a received datagram or part of the stream, and whether
-- OpenSSL has something to send in return.
decrypt :: Session -> ByteString -> IO ([ByteString], Bool)
decrypt session input = locked session $ \s buffer -> do
  feed s input
  contents <- whilePositive (sslRead s buffer (fromIntegral bufferSize)) (taken buffer)
  want <- sslWant s
  -- Anything but a wait for more input is an error or the server's farewell.
  when (null contents && want /= wantsInput) $ throwIO Lost
  pending <- bioPending =<< sslOutput s
  pure (contents, pending > 0)

-- | The records that tell the server that the session ends.
finish :: Session -> IO [ByteString]
finish session = locked session $ \s buffer -> sslShutdown s >> drain s buffer
