-- | The address under which the server sees a socket of the caller.
module IDR.Connectivity.Turn.Discovery (discover) where

import Control.Exception (bracket, throwIO)
import Control.Monad (guard)
import Crypto.Random (getRandomBytes)
import Data.ByteString (ByteString)
import IDR.Connectivity.Turn.Message
import IDR.Connectivity.Turn.Secure qualified as Secure
import IDR.Connectivity.Turn.Types
import Network.Socket (SockAddr (..))
import System.Timeout (timeout)

-- | Asks the server at the address, with the given ways to send a datagram to
-- it and to receive the next one from it, for the address that it sees. The
-- caller's socket can serve other traffic at the same time. Timers interrupt
-- `receive`, which must lose no datagram then, as a queue in STM does not. One
-- discovery at a time may use the same socket and server address.
discover :: Server -> Mode -> SockAddr -> (ByteString -> IO ()) -> IO ByteString -> IO SockAddr
discover server mode address send receive = case mode of
  UDP -> ask send (pure <$> receive)
  DTLS -> bracket connected (\session -> mapM_ send =<< Secure.finish session) $ \session ->
    ask (\message -> mapM_ send =<< Secure.encrypt session message) $ do
      (contents, pending) <- Secure.decrypt session =<< receive
      contents <$ if pending then mapM_ send =<< Secure.encrypt session "" else pure ()
  TLS -> throwIO (Unexpected "discovery over TLS, which has a socket of its own")
  where
    connected = timeout handshakeLimit (Secure.connect Secure.Datagrams server send receive) >>= maybe (throwIO TimedOut) pure
    handshakeLimit = 10 * 1000000
    ask put next = do
      transaction <- getRandomBytes 12
      let message = encode Nothing Request Binding transaction []
          attempt [] = throwIO TimedOut
          attempt (wait : later) = put message >> timeout wait (answer transaction next) >>= maybe (attempt later) pure
      attempt retransmissions
    answer transaction next =
      next >>= \contents -> case [m | Just m <- map decode contents, m.transaction == transaction, m.method == Binding, m.kind `elem` [Success, Failure]] of
        [] -> answer transaction next
        m : _ -> case observed m of
          Just mapped -> pure mapped
          Nothing -> throwIO (maybe (Unexpected "answer to a Binding request") Refused (guard (m.kind == Failure) >> errorCode m))
    observed m = do
      guard (m.kind == Success && not (unknownRequired m))
      mapped <- findAddress XorMappedAddress m
      mapped <$ guard (isInet mapped == isInet address)
    isInet = \case
      SockAddrInet {} -> True
      SockAddrInet6 _ _ (0, 0, 0xFFFF, _) _ -> True
      _ -> False
