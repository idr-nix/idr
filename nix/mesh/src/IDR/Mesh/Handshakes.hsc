-- Status needs only handshake timestamps. Never format the private key or
-- peer secrets in the device dump. A peer spanning several messages has
-- its timestamp only in the first fragment, but repeats its public key.
module IDR.Mesh.Handshakes (readHandshakes) where

#include <linux/wireguard.h>

import Control.Monad (unless)
import Data.Binary.Get (getInt64host, skip)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import IDR.Mesh.Namespace qualified as NS
import IDR.Netlink

readHandshakes :: NS.Workload -> IO [Integer]
readHandshakes ns = inNamespace (NS.path (NS.Pinned ns)) $ do
  parts <- wireGuardDevice "idr-mesh" $ do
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
