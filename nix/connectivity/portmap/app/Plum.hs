{-# LANGUAGE CApiFFI #-}

-- One UDP port mapping of libplum, which finds the router's protocol and
-- renews the lease on a thread of its own.
module Plum
  ( Mapping,
    Protocol (..),
    Status (..),
    External (..),
    start,
    query,
    release,
    leave,
  )
where

import Control.Monad (void, when)
import Data.IP (IPv4)
import Data.Word (Word16, Word32)
import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CChar, CInt (..))
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import Text.Read (readMaybe)

foreign import ccall safe "idr_plum_start" c_start :: Word32 -> CInt -> Word16 -> Word16 -> IO CInt

foreign import ccall safe "idr_plum_query" c_query :: CInt -> Ptr CInt -> Ptr CChar -> Ptr Word16 -> IO CInt

foreign import ccall safe "plum_destroy_mapping" c_destroy :: CInt -> IO CInt

foreign import ccall safe "plum_cleanup" c_cleanup :: IO CInt

foreign import capi "plum/plum.h value PLUM_MAX_HOST_LEN" hostLength :: CInt

foreign import capi "plum/plum.h value PLUM_STATE_SUCCESS" success :: CInt

foreign import capi "plum/plum.h value PLUM_PROTOCOL_ANY" anyProtocol :: CInt

foreign import capi "plum/plum.h value PLUM_PROTOCOL_PCP" pcpFamily :: CInt

foreign import capi "plum/plum.h value PLUM_PROTOCOL_UPNP" upnpFamily :: CInt

foreign import capi "plum/plum.h value PLUM_MAPPING_PROTOCOL_PCP" mappedPcp :: CInt

foreign import capi "plum/plum.h value PLUM_MAPPING_PROTOCOL_NATPMP" mappedNatPmp :: CInt

foreign import capi "plum/plum.h value PLUM_MAPPING_PROTOCOL_UPNP" mappedUpnp :: CInt

newtype Mapping = Mapping CInt

data Protocol = Pcp | NatPmp | Upnp deriving (Eq, Show)

data External = External {address :: IPv4, port :: Word16} deriving (Eq)

data Status = Mapped Protocol External | Unmapped | Ended

-- The router's address is in network byte order. libplum tries PCP and
-- NAT-PMP together, so either stands for both here.
start :: Word32 -> Maybe Protocol -> Word16 -> Maybe Word16 -> IO Mapping
start router protocol internal external = do
  result <- c_start router (maybe anyProtocol family protocol) internal (maybe 0 id external)
  when (result < 0) $ fail ("libplum did not start: error " ++ show result)
  pure (Mapping result)
  where
    family = \case
      Pcp -> pcpFamily
      NatPmp -> pcpFamily
      Upnp -> upnpFamily

query :: Mapping -> IO Status
query (Mapping identifier) =
  alloca $ \protocol -> allocaBytes (fromIntegral hostLength) $ \host -> alloca $ \external -> do
    state <- c_query identifier protocol host external
    found <- peek protocol
    if
      | state < 0 -> pure Ended
      -- libplum also succeeds without a router, when the machine's own
      -- address is public. There is no mapping then.
      | state == success,
        Just kind <- lookup found kinds -> do
          address <- readMaybe <$> peekCString (host :: CString)
          number <- peek external
          pure (maybe Unmapped (Mapped kind . (`External` number)) address)
      | otherwise -> pure Unmapped
  where
    kinds = [(mappedPcp, Pcp), (mappedNatPmp, NatPmp), (mappedUpnp, Upnp)]

-- Asks the router to delete the mapping and waits for its answer.
release :: Mapping -> IO ()
release (Mapping identifier) = c_destroy identifier >> void c_cleanup

-- Stops renewing the mapping, which stays on the router until it expires.
leave :: Mapping -> IO ()
leave _ = void c_cleanup
