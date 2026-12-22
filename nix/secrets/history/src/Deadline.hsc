-- Use a wall-clock deadline so time spent suspended counts too.
module Deadline (waitUntil) where

#include <time.h>

import Foreign
import Foreign.C

foreign import ccall safe "clock_nanosleep" sleepUntil :: CInt -> CInt -> Ptr () -> Ptr () -> IO CInt

waitUntil :: Integer -> IO ()
waitUntil deadline = allocaBytes #{size struct timespec} $ \spec -> do
  let (seconds, nanos) = deadline `divMod` 1000000000
  #{poke struct timespec, tv_sec} spec (fromInteger seconds :: CTime)
  #{poke struct timespec, tv_nsec} spec (fromInteger nanos :: CLong)
  let wait = do
        result <- sleepUntil #{const CLOCK_REALTIME} #{const TIMER_ABSTIME} spec nullPtr
        case result of
          0 -> pure ()
          _ | Errno result == eINTR -> wait
          _ -> ioError (errnoToIOError "clock_nanosleep" (Errno result) Nothing Nothing)
  wait
