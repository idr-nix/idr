-- Valkey's own judgement of the clients' and the exporter's rules, while
-- the system builds: a server that loads the ACL file, with placeholders
-- for the passwords, starts, and one that refuses a rule exits with
-- Valkey's message, which a deployment would otherwise meet as a failed
-- start.
module IDR.Valkey.CheckAcl
  ( checkAcl,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as M
import Data.Text.Encoding qualified as TE
import IDR.Valkey.Declaration
import IDR.Valkey.Render
import IDR.Valkey.Resp
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory)
import System.Exit (die)
import System.FilePath ((</>))
import System.Process (getProcessExitCode, proc, terminateProcess, waitForProcess, withCreateProcess)

checkAcl :: FilePath -> IO ()
checkAcl file = do
  d <- readDeclaration file
  directory <- (</> "idr-valkey-acl") <$> getTemporaryDirectory
  createDirectoryIfMissing True directory
  let path name = BC.pack (directory </> name)
      socket = directory </> "valkey.sock"
  let keys = concatMap (.passwords) (M.elems d.clients) ++ d.members
  BS.writeFile (directory </> "users.acl") =<< serverAcl (M.fromList [(k, "placeholder") | k <- keys]) d "placeholder" (Just "placeholder")
  -- The server's commands, as modules and renames make them, where no
  -- secret is needed for them.
  commands <- renderDirectives [x | x <- d.directives, x.name `elem` ["loadmodule", "rename-command"], all literal x.arguments]
  BS.writeFile (directory </> "valkey.conf") $
    BS.concat
      [ commands,
        line ["port", "0"],
        line ["unixsocket", quote (path "valkey.sock")],
        line ["aclfile", quote (path "users.acl")],
        line ["dir", quote (BC.pack directory)],
        line ["logfile", quote (path "valkey.log")],
        line ["save", quote ""],
        line ["appendonly", "no"]
      ]
  withCreateProcess (proc d.server [directory </> "valkey.conf"]) $ \_ _ _ server -> do
    let wait :: Int -> IO ()
        wait n = do
          exited <- getProcessExitCode server
          case exited of
            Just _ -> do
              message <- readFile (directory </> "valkey.log")
              die ("Valkey refuses the ACL rules of service " <> show d.unit <> ":\n" <> message)
            Nothing -> do
              answer <-
                try
                  ( with 1 (Socket socket) (Login "idr-local" "placeholder") $ \c -> do
                      -- CONFIG SET checks every name before applying values. End
                      -- with an unknown name so this never needs the real values.
                      let probe = "idr-check-live"
                      command 1 c (["CONFIG", "SET"] ++ concatMap (\name -> [TE.encodeUtf8 name, ""]) d.live ++ [probe, ""])
                  )
              case answer of
                Right reply -> do
                  terminateProcess server
                  void (waitForProcess server)
                  case reply of
                    Error e | "idr-check-live" `BS.isInfixOf` e -> pure ()
                    _ -> die ("Valkey cannot reload the declared settings: " <> describeReply reply)
                Left (_ :: SomeException)
                  | n > 0 -> threadDelay 100000 >> wait (n - 1)
                  | otherwise -> terminateProcess server >> die "Valkey did not start to check the ACL rules"
    wait 300
  where
    literal (Text _) = True
    literal _ = False
