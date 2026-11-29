-- Diagnostics on standard error, which systemd keeps in the journal.
module IDR.Common.Log
  ( logLine,
    describe,
    trySync,
  )
where

import Control.Exception (Exception (displayException), SomeAsyncException, SomeException (..), fromException, tryJust)
import Data.ByteString qualified as BS
import Data.Maybe (isNothing)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.IO (stderr)

-- Each message is written at once, so concurrent threads don't interleave.
logLine :: String -> IO ()
logLine message = BS.hPut stderr (TE.encodeUtf8 (T.pack (message ++ "\n")))

-- The exception's own message, without the backtrace GHC attaches.
describe :: SomeException -> String
describe (SomeException e) = displayException e

-- Catches what an action throws itself, never a cancellation, which is an
-- asynchronous exception (SomeAsyncException).
trySync :: IO a -> IO (Either SomeException a)
trySync = tryJust $ \e ->
  if isNothing (fromException e :: Maybe SomeAsyncException) then Just e else Nothing
