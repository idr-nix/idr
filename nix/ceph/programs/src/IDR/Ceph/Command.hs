-- Ceph's command-line programs. They read their standard input, so each gets
-- an empty one.
module IDR.Ceph.Command
  ( command,
    succeeds,
    output,
    perform,
  )
where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Process (filterBytes)
import System.Exit (ExitCode (..))
import System.Timeout (timeout)

-- The program's status, output and messages. One that does not end within
-- ten minutes, as when the cluster does not answer, is killed and fails.
command :: FilePath -> [String] -> IO (ExitCode, ByteString, ByteString)
command program arguments =
  timeout 600000000 (filterBytes program arguments BS.empty)
    >>= maybe (fail (unwords (program : take 4 arguments) ++ " did not end in time")) pure

succeeds :: FilePath -> [String] -> IO Bool
succeeds program arguments = (\(status, _, _) -> status == ExitSuccess) <$> command program arguments

-- The program's output; fails with its messages unless it succeeds.
output :: FilePath -> [String] -> IO ByteString
output program arguments = do
  (status, shown, errors) <- command program arguments
  unless (status == ExitSuccess) $
    fail (unwords (program : take 4 arguments) ++ " failed: " ++ said status shown errors)
  pure shown

perform :: FilePath -> [String] -> IO ()
perform program arguments = () <$ output program arguments

-- What a program that failed said: its messages, or else its output and
-- status, as some programs tell their errors there or not at all.
said :: ExitCode -> ByteString -> ByteString -> String
said status shown errors
  | not (T.null message) = T.unpack message
  | otherwise = show status ++ (if T.null printed then "" else ": " ++ T.unpack (T.take 500 printed))
  where
    message = T.strip (TE.decodeUtf8Lenient errors)
    printed = T.strip (TE.decodeUtf8Lenient shown)
