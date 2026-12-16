module Main (main) where

import Control.Monad (join)
import Data.String (IsString)
import Data.Text qualified as T
import IDR.Common.Certificate (parseFingerprint)
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Agent qualified as Agent
import IDR.Mesh.Attachment qualified as A
import IDR.Mesh.Firewall qualified as Firewall
import IDR.Mesh.Health qualified as Health
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Netd.Server qualified as Server
import IDR.Mesh.Netd.Shared qualified as Shared
import IDR.Mesh.Port (parsePort)
import IDR.Mesh.Readiness qualified as R
import IDR.Mesh.Rolling qualified as Rolling
import IDR.Mesh.Singleton qualified as Singleton
import IDR.Mesh.Status qualified as Status
import Options.Applicative

main :: IO ()
main = join (customExecParser (prefs showHelpOnEmpty) parser)
  where
    description = progDesc "Manage the IDR WireGuard service mesh"
    parser = info (commands <**> helper) (fullDesc <> description)

commands :: Parser (IO ())
commands =
  subcommands
    [ subcommand "agent" agentHelp (Agent.run <$> agent),
      subcommand "instance-name" "Prepare the persistent instance name" $
        Inventory.generateName <$> readArg "SERVICE" NS.parseService <*> arg "FILE",
      subcommand "health" "Answer WireGuard UDP health probes" (pure Health.serve),
      subcommand "netd" "Serve privileged mesh requests on the activated socket" $
        Server.serve <$> netd,
      subcommand "ctl" "Send a request to idr-mesh netd" ctl,
      subcommand "singleton-monitor" "Stop an active workload when its registration expires" $
        Singleton.monitor <$> readArg "SERVICE" NS.parseService,
      subcommand "turn" "Coordinate service maintenance and native restarts" Rolling.commands,
      subcommand "status" "Print each workload's mesh state as JSON; needs root" (pure Status.printStatus),
      subcommand "metrics" "Write mesh metrics in the Prometheus text format; needs root" $
        Status.writeMetrics <$> arg "FILE",
      subcommand "prepare-zones" "Prepare DNS zone files for the namespace resolver" (pure Server.prepareDns),
      subcommand "firewall" "Manage workloads' firewalls and nftables tables in their namespaces" firewall
    ]
  where
    agentHelp = "Register and retire this host's mesh instances"

agent :: Parser Agent.Config
agent =
  Agent.Config
    <$> readArg "HEALTH-PORT" parsePort
    <*> arg "CLUSTERS"
    <*> many publicAddress
    <*> optional (strOption (long "transport" <> metavar "FILE" <> help "Publish the machine transport that idr-connectivity writes to this file"))
  where
    publicAddress =
      option (eitherReader Addresses.parseAddress) $
        long "public-address"
          <> metavar "ADDRESS"
          <> help "Advertise this address instead of discovering public addresses"

netd :: Parser Server.Config
netd =
  Server.Config
    <$> readArg "FIRST-PORT" parsePort
    <*> readArg "LAST-PORT" parsePort

ctl :: Parser (IO ())
ctl =
  subcommands
    [ subcommand "attach" "Attach a mesh template to a network namespace" $
        Netd.attach <$> readArg "TEMPLATE" A.parseTemplate <*> token <*> arg "NETNS" <*> optional (readArg "NAME" A.parseLabel),
      subcommand "detach" "Fence and release an attachment" $
        Netd.request . Netd.Detach <$> token,
      subcommand "readiness" "Set an attachment's readiness" $
        (\k r -> Netd.request (Netd.Readiness k r)) <$> token <*> readArg "STATE" state,
      subcommand "adopt" "Confirm that an attachment's processes trust the certificates of this generation, and no longer those of an earlier one" $
        (\k generation -> Netd.request (Netd.Adopt k generation)) <$> token <*> arg "GENERATION",
      subcommand "detach-all" "Fence and release all runtime mesh namespaces" $
        pure Server.detachAll,
      subcommand "refresh-attachments" "Apply attachment policies and fence withdrawn templates" $
        pure (Netd.requestWithin 900 Netd.RefreshAttachments),
      subcommand "up" "Configure a workload's WireGuard transport" $
        send Netd.Up,
      subcommand "down" "Remove its WireGuard transport" $
        Netd.requestDown <$> service,
      subcommand "migrate-transport" "Recreate a running workload's WireGuard transport in physical" $
        send Netd.MigrateTransport,
      subcommand "apply" "Apply a workload's declarations and stored desired state again" $
        send Netd.Apply,
      subcommand "prepare" "Remove a starting workload's outdated shared values and trusted certificates" $
        Shared.prepareWorkload <$> service,
      subcommand "ensure" "Create a workload's directories of shared values and trusted certificates, without waiting for any" $
        Netd.request . Netd.Prepare <$> service,
      subcommand "refresh" "Apply the configuration and system certificates to workloads' shared values and trust bundles" $
        -- Every workload in turn, each after its other work.
        pure (Netd.requestWithin 900 Netd.Refresh),
      subcommand "report" "Report the certificates of a value of a workload's service that it relies on, by their SHA-256 fingerprints" $
        (\ns name fingerprints -> Netd.request (Netd.Report ns name fingerprints))
          <$> service
          <*> arg "NAME"
          <*> many (readArg "FINGERPRINT" (parseFingerprint . T.pack))
    ]
  where
    token = readArg "KEY" A.parseKey
    state name
      | name `elem` ["unknown", "unready", "ready", "draining"] = Right (R.Readiness (T.pack name) mempty)
      | otherwise = Left "Expected unknown, unready, ready or draining"
    service = readArg "SERVICE" NS.parseService
    send request = Netd.request . request <$> service

firewall :: Parser (IO ())
firewall =
  subcommands
    [ subcommand "apply" "Apply a starting workload's firewall" $
        Firewall.apply <$> service,
      subcommand "unmark" "Forget that a workload's firewall was applied" $
        Firewall.unmark <$> service,
      subcommand "refresh" "Apply the configuration's firewalls to the workloads that have a namespace" $
        pure Firewall.refresh
    ]
  where
    service = readArg "SERVICE" NS.parseService

arg :: (IsString a) => String -> Parser a
arg name = strArgument (metavar name)

readArg :: String -> (String -> Either String a) -> Parser a
readArg name readValue = argument (eitherReader readValue) (metavar name)

type Command = Mod CommandFields (IO ())

subcommand :: String -> String -> Parser (IO ()) -> Command
subcommand name description parser = command name (info (parser <**> helper) (progDesc description))

subcommands :: [Command] -> Parser (IO ())
subcommands = subparser . mconcat
