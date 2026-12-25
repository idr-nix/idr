-- What a mapping depends on: the machine's place in the local network.
module Uplink
  ( Uplink (..),
    current,
    same,
  )
where

import Data.Bits (testBit)
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Maybe (listToMaybe)
import Data.Word (Word32)
import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Numeric (readHex)
import System.Clock (Clock (Boottime, Monotonic), getTime, sec)
import System.IO (readFile')
import Text.Read (readMaybe)

foreign import ccall unsafe "plum_get_local_address" localAddress :: CString -> CSize -> IO CInt

data Uplink = Uplink
  { interface :: String,
    -- In network byte order.
    gateway :: Word32,
    local :: String,
    -- Seconds this machine has spent suspended.
    suspended :: Int64
  }

-- A lease runs on while the machine is suspended, but libplum's clock does
-- not. The two clocks are read one after the other and rounded.
same :: Uplink -> Uplink -> Bool
same a b =
  a.interface == b.interface
    && a.gateway == b.gateway
    && a.local == b.local
    && abs (a.suspended - b.suspended) <= 1

-- Nothing without an IPv4 default gateway. libplum also reads the main table
-- and takes the route with the lowest metric.
current :: IO (Maybe Uplink)
current = do
  routes <- lines <$> readFile' "/proc/net/route"
  local <- allocaBytes size $ \buffer -> do
    result <- localAddress buffer (fromIntegral size)
    if result < 0 then pure Nothing else Just <$> peekCString buffer
  awake <- getTime Monotonic
  elapsed <- getTime Boottime
  pure $ do
    (_, interface, gateway) <- listToMaybe (sortOn (\(metric, _, _) -> metric) [route | Just route <- map (parse . words) routes])
    address <- local
    pure (Uplink interface gateway address (sec elapsed - sec awake))
  where
    size = 64
    parse (interface : "00000000" : router : flags : _ : _ : metric : "00000000" : _) = do
      set <- hex flags
      -- RTF_GATEWAY
      if testBit set 1 then (,interface,) <$> (readMaybe metric :: Maybe Word32) <*> hex router else Nothing
    parse _ = Nothing
    hex text = case readHex text of
      [(value, "")] -> Just (value :: Word32)
      _ -> Nothing
