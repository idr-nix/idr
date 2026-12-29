-- Only the connection setup speaks RESP. Thereafter the two sockets belong
-- to each other until either closes or the primary changes.
module Connection (family, connect, command, bounded, authenticate, relay) where

import Control.Concurrent.Async (race_)
import Control.Exception (bracketOnError)
import Control.Monad (unless, when)
import Data.ByteArray (constEq)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (toUpper)
import Data.IORef
import Database.Redis.Protocol (Reply (..), renderRequest, reply)
import Network.Socket qualified as N
import Network.Socket.ByteString (recv, sendAll)
import Scanner qualified
import System.Timeout (timeout)

bounded :: Int -> IO a -> IO a
bounded seconds action =
  timeout (seconds * 1000000) action >>= maybe (fail "Valkey handshake timed out") pure

connect :: N.SockAddr -> IO N.Socket
connect address = bracketOnError (N.socket (family address) N.Stream 0) N.close $ \sock -> do
  N.setSocketOption sock N.NoDelay 1
  N.setSocketOption sock N.KeepAlive 1
  bounded 2 (N.connect sock address)
  pure sock

-- Bound the handshake independently of the size of application commands.
frame :: N.Socket -> Int -> IO (Reply, ByteString)
frame sock limit = do
  budget <- newIORef limit
  let more = do
        left <- readIORef budget
        unless (left > 0) (fail "Valkey handshake too large")
        chunk <- recv sock (min left 4096)
        when (BS.null chunk) (fail "Valkey peer closed")
        writeIORef budget (left - BS.length chunk)
        pure chunk
  Scanner.scanWith more reply BS.empty >>= \case
    Scanner.Done rest r -> pure (r, rest)
    _ -> fail "Invalid Valkey handshake"

command :: N.Socket -> [ByteString] -> IO Reply
command sock request = do
  sendAll sock (renderRequest request)
  (answer, trailing) <- frame sock 1048576
  unless (BS.null trailing) (fail "Unexpected data during Valkey handshake")
  pure answer

-- Only the default user is local. Never give the application the authority
-- to choose the account with which the proxy signs in. Preserve pipelining.
authenticate :: N.Socket -> Maybe ByteString -> IO ByteString
authenticate _ Nothing = pure BS.empty
authenticate sock (Just password) = do
  (request, rest) <- frame sock 16384
  let upper = BC.map toUpper
      valid user supplied = user == "default" && constEq supplied password
      accepted = sendAll sock "+OK\r\n" >> pure rest
      reject = sendAll sock "-WRONGPASS Local Valkey authentication required\r\n" >> fail "Local login refused"
      argument (Bulk (Just s)) = Just s
      argument _ = Nothing
  case request of
    MultiBulk (Just args) -> case traverse argument args of
      Just [op, p] | upper op == "AUTH", constEq p password -> accepted
      Just [op, u, p] | upper op == "AUTH", valid u p -> accepted
      Just (op : version : auth : u : p : more)
        | upper op == "HELLO",
          upper auth == "AUTH",
          valid u p,
          version == "2" || version == "3" ->
            pure (renderRequest ("HELLO" : version : more) <> rest)
      _ -> reject
    _ -> reject

relay :: N.Socket -> N.Socket -> ByteString -> IO ()
relay client server initial = do
  sendAll server initial
  race_ (copy client server) (copy server client)
  where
    copy from to = do
      chunk <- recv from 32768
      unless (BS.null chunk) (sendAll to chunk >> copy from to)

family :: N.SockAddr -> N.Family
family (N.SockAddrInet _ _) = N.AF_INET
family (N.SockAddrInet6 _ _ _ _) = N.AF_INET6
family (N.SockAddrUnix _) = N.AF_UNIX
