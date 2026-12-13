{-# LANGUAGE CApiFFI #-}

-- Use the same stateless, terse rendering as nft -s -t. Each context
-- opens its own socket on the bound thread in the target namespace.
module IDR.Netlink.Nft (tables, chain, table) where

import Control.Exception (bracket)
import Control.Monad (unless, when)
import Data.Bits ((.|.))
import Data.ByteString qualified as BS
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CUInt (..))
import Foreign.Ptr (Ptr, nullPtr)
import IDR.Netlink (inNamespace)

data Context

foreign import ccall safe "nft_ctx_new" create :: CUInt -> IO (Ptr Context)

foreign import ccall safe "nft_ctx_free" release :: Ptr Context -> IO ()

foreign import ccall unsafe "nft_ctx_buffer_output" bufferOutput :: Ptr Context -> IO CInt

foreign import ccall unsafe "nft_ctx_buffer_error" bufferError :: Ptr Context -> IO CInt

foreign import ccall unsafe "nft_ctx_output_set_flags" flags :: Ptr Context -> CUInt -> IO ()

foreign import ccall safe "nft_run_cmd_from_buffer" run :: Ptr Context -> CString -> IO CInt

foreign import ccall unsafe "nft_ctx_get_output_buffer" output :: Ptr Context -> IO CString

foreign import ccall unsafe "nft_ctx_get_error_buffer" errors :: Ptr Context -> IO CString

foreign import capi "nftables/libnftables.h value NFT_CTX_OUTPUT_STATELESS" stateless :: CUInt

foreign import capi "nftables/libnftables.h value NFT_CTX_OUTPUT_TERSE" terse :: CUInt

foreign import capi "nftables/libnftables.h value NFT_CTX_OUTPUT_JSON" json :: CUInt

list :: FilePath -> CUInt -> String -> (CString -> IO a) -> IO a
list path format command copy = inNamespace path $
  bracket acquire release $ \ctx -> do
    out <- bufferOutput ctx
    err <- bufferError ctx
    unless (out == 0 && err == 0) (fail "Cannot buffer nft output")
    flags ctx (terse .|. format)
    result <- withCString ("list " ++ command) (run ctx)
    buffer <- if result == 0 then output ctx else errors ctx
    when (buffer == nullPtr) (fail (path ++ ": missing nft output"))
    if result == 0
      then copy buffer
      else do
        problem <- peekCString buffer
        fail (path ++ ": " ++ take 1000 problem)
  where
    acquire = do
      ctx <- create 0
      when (ctx == nullPtr) (fail "Cannot create nft context")
      pure ctx

tables :: FilePath -> IO BS.ByteString
tables path = list path (json .|. stateless) "tables" BS.packCString

chain :: FilePath -> (String, String, String) -> IO BS.ByteString
chain path (family, name, key) = list path json (unwords ["chain", family, name, key]) BS.packCString

table :: FilePath -> (String, String) -> IO String
table path (family, name) = list path stateless (unwords ["table", family, name]) peekCString
