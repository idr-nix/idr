-- Status needs only handshake timestamps. Never format the private key or
-- peer secrets in the device dump. A peer spanning several messages has
-- its timestamp only in the first fragment, but repeats its public key.
module IDR.Mesh.Handshakes (readHandshakes) where

#include <linux/genetlink.h>
#include <linux/wireguard.h>

import Control.Exception (bracket)
import Control.Monad (unless)
import Data.Binary.Get (getInt64host, getWord16host, skip)
import Data.Binary.Put
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Word (Word16, Word8)
import IDR.Mesh.Namespace qualified as NS
import IDR.Netlink
import Network.Socket (close)

request :: Word8 -> Word8 -> Word16 -> String -> BS.ByteString
request cmd version key name = BL.toStrict . runPut $ do
  putWord8 cmd
  putWord8 version
  putWord16host 0
  let size = length name + 5
  putWord16host (fromIntegral size)
  putWord16host key
  putByteString (B.pack name)
  putByteString (BS.replicate (1 + mod (-size) 4) 0)

readHandshakes :: NS.Workload -> IO [Integer]
readHandshakes ns = inNamespace (NS.path (NS.Pinned ns)) $
  bracket (subscribe #{const NETLINK_GENERIC} 0) close $ \s -> do
    let lookupFamily = request #{const CTRL_CMD_GETFAMILY} 1 #{const CTRL_ATTR_FAMILY_NAME} #{const_str WG_GENL_NAME}
    [Just family] <-
      exchange s #{const GENL_ID_CTRL} #{const GENL_ID_CTRL} False lookupFamily $
        skip 4 >> attributes >>= readAttr getWord16host #{const CTRL_ATTR_FAMILY_ID}
    let device = request #{const WG_CMD_GET_DEVICE} #{const WG_GENL_VERSION} #{const WGDEVICE_A_IFNAME} "idr-mesh"
    parts <- exchange s family family True device $ do
      skip 4
      attrs <- attributes
      entries <- fromMaybe [] <$> readAttr attributeList #{const WGDEVICE_A_PEERS} attrs
      mapM peer entries
    pure (M.elems (M.fromListWith max (concat parts)))
 where
  peer (_, bytes) = do
    -- The nested peer record has its own attribute stream.
    attrs <- decode attributes bytes
    key <- maybe (fail "Missing peer public key") pure (M.lookup #{const WGPEER_A_PUBLIC_KEY} attrs)
    unless (BS.length key == 32) (fail "Invalid peer public key")
    stamp <- readAttr (getInt64host <* skip 8) #{const WGPEER_A_LAST_HANDSHAKE_TIME} attrs
    pure (BS.copy key, fromIntegral (fromMaybe 0 stamp))
