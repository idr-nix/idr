-- Ceph's command-line programs. They read their standard input, so each gets
-- an empty one.
module IDR.Ceph.Command
  ( command,
    succeeds,
    output,
    perform,
    Reply (..),
    consult,
    answered,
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

-- What became of a command to the cluster. It connects first, which it
-- cannot while the monitors have no quorum, nor while they do not know the
-- key, as before the declared state is applied. The rest is an answer, which
-- may be a refusal.
data Reply = Unreachable String | UnknownKey String | Answered ExitCode ByteString String

-- Asks the cluster through `ceph`, which gets the input.
consult :: [String] -> ByteString -> IO Reply
consult arguments input = do
  ended <- timeout 90000000 (filterBytes "ceph" (["--connect-timeout", "20"] ++ arguments) input)
  pure $ case ended of
    Nothing -> Unreachable "no answer in time"
    Just (status, shown, errors)
      | status == ExitSuccess || any answer told -> Answered status shown reason
      | status == ExitFailure 13 -> UnknownKey reason
      | otherwise -> Unreachable reason
      where
        told = filter (not . T.null) (map T.strip (T.lines (TE.decodeUtf8Lenient errors)))
        reason = if null told then "no answer" else T.unpack (last told)
  where
    -- How `ceph` begins an error of the cluster's, or a lost connection's.
    answer line = "Error E" `T.isPrefixOf` line && not ("Error ETIMEDOUT" `T.isPrefixOf` line)

-- The cluster's answer to the entity, or what the cluster has yet to do
-- before it gives one.
answered :: String -> Reply -> Either String (ExitCode, ByteString, String)
answered entity reply = case reply of
  Unreachable reason -> Left ("the cluster's monitors to answer " ++ entity ++ ": " ++ reason)
  UnknownKey reason -> Left ("the cluster to take the key of " ++ entity ++ ": " ++ reason)
  Answered status shown reason -> Right (status, shown, reason)

-- What a program that failed said: its messages, or else its output and
-- status, as some programs tell their errors there or not at all.
said :: ExitCode -> ByteString -> ByteString -> String
said status shown errors
  | not (T.null message) = T.unpack message
  | otherwise = show status ++ (if T.null printed then "" else ": " ++ T.unpack (T.take 500 printed))
  where
    message = T.strip (TE.decodeUtf8Lenient errors)
    printed = T.strip (TE.decodeUtf8Lenient shown)
