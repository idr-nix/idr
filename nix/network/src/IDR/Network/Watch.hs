-- A socket stays in the network namespace which created it. Enter it
-- only on a dedicated OS thread while opening the route and nftables
-- multicast sockets. Events carry no authority: they request a fresh dump.
module IDR.Network.Watch (watch, Notice (..)) where

import Control.Concurrent.Async (concurrently_)
import Control.Exception (bracket, bracketOnError, finally, onException)
import Control.Monad (forever, unless, when)
import Data.Binary.Get (Get, getByteString, getWord16host, getWord32host, isEmpty, isolate, runGetOrFail, skip)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import IDR.Network.Netlink (inNamespace, subscribe)
import Network.Socket (close)
import Network.Socket.ByteString (recv)

-- A datagram may contain changes to several tables. In nf_tables
-- attribute ID 1 denotes the table name for these message types.
-- NEWGEN ends a transaction, including those of other table owners.
relevant :: [String] -> B.ByteString -> Either String Bool
relevant names bytes
  | B.null bytes || B.length bytes >= 65536 = Left "Empty or truncated datagram"
  | otherwise = case runGetOrFail (manyMessages False) (BL.fromStrict bytes) of
      Left (_, _, err) -> Left err
      Right (_, _, changed) -> Right changed
  where
    manyMessages changed = do
      done <- isEmpty
      if done
        then pure changed
        else do
          size <- fromIntegral <$> getWord32host
          kind <- getWord16host
          unless (size >= 20 && size <= B.length bytes && div kind 256 == 10) (fail "Unknown netlink message")
          skip 14
          found <- isolate (size - 20) $ case mod kind 256 of
            15 -> False <$ skip (size - 20)
            op | elem op [0, 2, 3, 5, 6, 8, 9, 11, 12, 14, 18, 20, 22, 24, 26, 27, 28, 29, 30, 31, 32] -> attributes Nothing
            _ -> fail "Unknown nftables operation"
          align size
          manyMessages (changed || found)
    align size = skip (mod (-size) 4)
    attributes :: Maybe Bool -> Get Bool
    attributes found = do
      done <- isEmpty
      if done
        then maybe (fail "Missing table name") pure found
        else do
          size <- fromIntegral <$> getWord16host
          kind <- getWord16host
          when (size < 4) (fail "Invalid netlink attribute")
          payload <- getByteString (size - 4)
          align size
          if kind /= 1
            then attributes found
            else do
              unless (found == Nothing && B.length payload > 1 && B.last payload == '\0') (fail "Invalid table name")
              attributes (Just (elem (B.unpack (B.init payload)) names))

data Notice = Route | ManagedTable | OtherTable | Resync deriving (Eq, Ord, Show)

watch :: FilePath -> [String] -> (Notice -> IO ()) -> IO ()
watch path names wake = bracket create release $ \(a, b) ->
  onException (concurrently_ (forever (recv a 65536 >> wake Route)) (forever (recv b 65536 >>= notify))) (wake Resync)
  where
    notify bytes = case relevant names bytes of
      Left _ -> wake Resync
      Right True -> wake ManagedTable
      Right False -> wake OtherTable
    release (a, b) = close a `finally` close b
    create = inNamespace path $
      -- Link, address, route and rule changes. NFNLGRP_NFTABLES is group 7.
      bracketOnError (subscribe 0 2147747281) close $
        \a -> (a,) <$> subscribe 12 64
