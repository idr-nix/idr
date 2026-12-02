module IDR.Mesh.Duration (Seconds, parseSeconds, secondsValue, milliseconds, bootMicros) where

import Data.Int (Int64)
import System.Clock (Clock (Boottime), getTime, toNanoSecs)
import Text.Read (readMaybe)

newtype Seconds = Seconds Int64

parseSeconds :: Int64 -> Int64 -> String -> Either String Seconds
parseSeconds least most value = case readMaybe value :: Maybe Integer of
  Just n | n >= toInteger least && n <= toInteger most -> Right (Seconds (fromInteger n))
  _ -> Left ("Expected a duration between " ++ show least ++ " and " ++ show most ++ " seconds")

secondsValue :: Seconds -> Int64
secondsValue (Seconds n) = n

milliseconds :: Seconds -> Integer
milliseconds seconds = toInteger (secondsValue seconds) * 1000

-- Includes time spent suspended. A machine that resumes after the etcd
-- lease expired cannot use a pre-suspend confirmation to renew its fence.
bootMicros :: IO Integer
bootMicros = (`div` 1000) . toNanoSecs <$> getTime Boottime
