module Main (main) where

import Data.Text qualified as T
import IDR.Worker.Check (capability)
import IDR.Worker.Enter (enter, finish)
import IDR.Worker.Ids qualified as Ids
import IDR.Worker.Init qualified as Init
import IDR.Worker.Namespaces
import IDR.Worker.Settings (readSettings)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.IO (hPutStrLn, stderr)
import Text.Read (readMaybe)

usage :: IO a
usage = do
  hPutStrLn stderr "usage: idr-kubernetes-worker ids (status [--json] | refresh | check DECLARED | retire UNIT [--absent PATH]... [--confirm]) MACHINE"
  hPutStrLn stderr "       idr-kubernetes-worker (reserve | namespaces | host | stop | finish | check CAPABILITY) SETTINGS"
  hPutStrLn stderr "       idr-kubernetes-worker (enter ROLE | expose) SETTINGS -- PROGRAM ARGS..."
  exitWith (ExitFailure 2)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["ids", "status", machine] -> Ids.readMachine machine >>= \m -> Ids.status m False
    ["ids", "status", "--json", machine] -> Ids.readMachine machine >>= \m -> Ids.status m True
    ["ids", "check", declared, machine] -> Ids.readMachine machine >>= Ids.checkDeclared declared
    ["ids", "refresh", machine] -> Ids.readMachine machine >>= Ids.refresh
    "ids" : "retire" : unit : rest
      | Just (erased, confirmed, machine) <- retirement rest ->
          Ids.readMachine machine >>= \m -> Ids.retire m (T.pack unit) erased confirmed
    ["reserve", path] -> readSettings path >>= reserveIds
    ["namespaces", path] -> readSettings path >>= keep path
    ["host", path] -> readSettings path >>= hostMode
    ["stop", path] -> readSettings path >>= stop
    ["finish", path] -> readSettings path >>= finish
    ["check", kind, path] -> readSettings path >>= \s -> capability s kind
    ["init", path, fd] | Just n <- readMaybe fd -> readSettings path >>= \s -> Init.run s n
    ["reap", fd] | Just n <- readMaybe fd -> Init.reap n
    "enter" : role : path : "--" : command -> readSettings path >>= \s -> enter s (T.pack role) command
    "expose" : path : "--" : command -> readSettings path >>= \s -> expose s (drop 1 command)
    _ -> usage
  where
    retirement ("--absent" : path : rest) = (\(paths, confirmed, machine) -> (path : paths, confirmed, machine)) <$> retirement rest
    retirement ("--confirm" : rest) = (\(paths, _, machine) -> (paths, True, machine)) <$> retirement rest
    retirement [machine] = Just ([], False, machine)
    retirement _ = Nothing
