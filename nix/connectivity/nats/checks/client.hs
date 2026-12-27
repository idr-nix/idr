{-# LANGUAGE OverloadedStrings #-}

-- Follows the files subjects and publish in a directory: the subjects to
-- subscribe to, and lines of a subject and a payload to send every second.
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Concurrent.STM
import Control.Monad (forM_, forever, unless)
import Data.ByteString.Char8 qualified as B8
import Data.Text qualified as T
import IDR.Connectivity.Rendezvous
import System.Directory (doesFileExist)
import System.Environment (getArgs)
import System.IO (BufferMode (LineBuffering), hSetBuffering, stdout)

main :: IO ()
main = do
  [directory, name, ports, first, authority] <- getArgs
  hSetBuffering stdout LineBuffering
  subjects <- newTVarIO []
  outgoing <- newTBQueueIO 16
  let file = (directory <>) . ("/" <>)
      linesOf path = do
        present <- doesFileExist path
        if present then B8.lines <$> B8.readFile path else pure []
      server to =
        Server
          { domain = name,
            port = read to,
            group = T.pack "beta",
            trustedCa = if null authority then Nothing else Just authority,
            passwordFile = file "password",
            previousPasswordFile = Just (file "previous"),
            tlsFirst = first == "first"
          }
      follow = forever $ do
        linesOf (file "subjects") >>= atomically . writeTVar subjects
        messages <- linesOf (file "publish")
        forM_ messages $ \line -> atomically $ do
          full <- isFullTBQueue outgoing
          unless full $ writeTBQueue outgoing (B8.drop 1 <$> B8.break (== ' ') line)
        threadDelay 1000000
      arrived subject payload = B8.putStrLn ("message " <> subject <> " " <> payload)
      status text
        | text `elem` statuses = putStrLn ("status " <> text)
        | otherwise = errorWithoutStackTrace "undeclared status"
      connect = case words ports of
        [to] -> run (server to) (readTVar subjects) outgoing arrived status
        many -> runServers [(server to, status) | to <- many] (readTVar subjects) outgoing arrived
  race_ follow connect
