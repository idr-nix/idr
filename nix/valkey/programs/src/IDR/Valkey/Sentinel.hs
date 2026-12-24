-- The Sentinel's configuration at each of its starts. Sentinel rewrites its
-- file with what it learns: the primary after a failover, its identity, its
-- epochs, and the replicas and Sentinels that it found. That state carries
-- over, and the rest is written as declared. A Sentinel without state
-- monitors the primary that the service's other Sentinels name, or decides
-- with the kernel's `seed` that its own member is the first; an arbiter's
-- only ever monitors another.
module IDR.Valkey.Sentinel
  ( await,
    serve,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (listToMaybe)
import IDR.Common.File (readOptionalFile)
import IDR.Common.Log (logLine)
import IDR.Valkey.Declaration
import IDR.Valkey.Discovery
import IDR.Valkey.Kernel.Types qualified as K
import IDR.Valkey.Render
import MAlonzo.Code.IDR.Valkey.Foreign (seed)
import System.FilePath ((</>))
import System.Posix.Process (executeFile)
import System.Systemd.Daemon (notifyReady)
import Text.Read (readMaybe)

configPath :: Declaration -> FilePath
configPath d = d.paths.state </> "sentinel.conf"

previous :: Declaration -> IO [ByteString]
previous d = maybe [] BC.lines <$> readOptionalFile (configPath d)

declaredSentinel :: Declaration -> IO Sentinel
declaredSentinel d = maybe (fail "the service has no Sentinel") pure d.sentinel

-- Checks the local inputs, then finds the primary to monitor.
await :: Declaration -> IO Endpoint
await d = do
  s <- declaredSentinel d
  passwords <- readPasswords d
  void (sentinelAcl passwords d "check" Nothing)
  mapM_ renderDirectives [s.directives, s.monitor]
  -- The exporter starts with this unit, also while it waits.
  void (exporterLogin d d.paths.sentinelRuntime)
  old <- previous d
  maybe (seedMonitor d s) pure $
    listToMaybe [Endpoint h p | ("sentinel" : "monitor" : "valkey" : h : p' : _) <- map BC.words old, Just p <- [readMaybe (BC.unpack p')]]

serve :: Endpoint -> Declaration -> IO ()
serve primary d = do
  s <- declaredSentinel d
  password <- newLocalPassword d.paths.sentinelRuntime
  passwords <- readPasswords d
  metrics <- exporterLogin d d.paths.sentinelRuntime
  writePrivate (sentinelAclPath d) =<< sentinelAcl passwords d password metrics
  state <- filter (kept . BC.words) <$> previous d
  own <- ownHost d
  auth <- firstPassword passwords d.members
  declared <- renderDirectives s.directives
  monitor <- renderDirectives s.monitor
  writePrivate (configPath d) $
    BS.concat
      [ "# Written by idr-valkey at every start of the Sentinel, with the state that Sentinel wrote here before.\n",
        declared,
        line ["supervised", "systemd"],
        line ["dir", quote (BC.pack d.paths.state)],
        line ["unixsocket", quote (BC.pack (d.paths.sentinelRuntime </> "sentinel.sock"))],
        line ["aclfile", quote (BC.pack (sentinelAclPath d))],
        line ["sentinel", "resolve-hostnames", "yes"],
        line ["sentinel", "announce-hostnames", "yes"],
        line ["sentinel", "announce-ip", own],
        line ["sentinel", "sentinel-user", "idr"],
        line ["sentinel", "sentinel-pass", quote auth],
        line ["sentinel", "monitor", "valkey", primary.address, BC.pack (show primary.port), BC.pack (show s.quorum)],
        monitor,
        line ["sentinel", "auth-user", "valkey", "idr"],
        line ["sentinel", "auth-pass", "valkey", quote auth],
        BS.concat (map (<> "\n") state)
      ]
  executeFile d.server False [configPath d, "--sentinel"] Nothing
  where
    kept :: [ByteString] -> Bool
    kept ("sentinel" : k : _) | k `elem` ["myid", "current-epoch"] = True
    kept ("sentinel" : k : "valkey" : _) = k `elem` ["config-epoch", "leader-epoch", "known-replica", "known-slave", "known-sentinel"]
    kept _ = False

-- The first primary that this Sentinel monitors. A member that would start
-- a new deployment without data asks twice, so that a Sentinel of the
-- service that restarts meanwhile still answers.
seedMonitor :: Declaration -> Sentinel -> IO Endpoint
seedMonitor d s = do
  own <- ownHost d
  found <- dataFound d
  let decide :: Int -> Bool -> IO Endpoint
      decide n asked = do
        initial <- founder d s own
        heard <- answers d s
        let answer = best heard
        case (seed K.Fresh (classify own answer) found initial, answer) of
          _ | any (.failover) heard -> wait n asked "Waiting for the Sentinels' failover to end"
          -- An arbiter, which holds no data, monitors the primary that the
          -- other Sentinels name.
          (_, Just a) | s.arbiter -> pure a.primary
          _ | s.arbiter -> wait n asked "Waiting for a Sentinel of the service to name the primary"
          (K.Follow, Just a) -> pure a.primary
          (K.Self, _)
            | found == K.Empty && not asked -> threadDelay 5000000 >> decide n True
            | otherwise -> do
                logLine "Monitoring this member as the primary"
                pure (Endpoint own d.port)
          _ -> wait n asked "Waiting for a Sentinel of the service to name the primary"
      wait n asked message = do
        when (n == 0) (void notifyReady)
        when (n `mod` 15 == 0) (logLine message)
        threadDelay 2000000
        decide (n + 1) asked
  decide 0 False
