module Main (main) where

import Control.Monad (join)
import Data.String (IsString)
import Data.Text qualified as T
import IDR.Common.Certificate (parseFingerprint)
import IDR.Mesh.Addresses qualified as Addresses
import IDR.Mesh.Agent qualified as Agent
import IDR.Mesh.Dns.Transport qualified as DnsTransport
import IDR.Mesh.Firewall qualified as Firewall
import IDR.Mesh.Health qualified as Health
import IDR.Mesh.Inventory qualified as Inventory
import IDR.Mesh.Link qualified as Link
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.Netd.Server qualified as Server
import IDR.Mesh.Netd.Shared qualified as Shared
import IDR.Mesh.Port (parsePort)
import IDR.Mesh.Publish qualified as Publish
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
      subcommand "dns-transport" "Manage the isolated mesh DNS namespace and links" dnsTransport,
      subcommand "publish" "Manage the links that carry a workload's published ports" publish,
      subcommand "link" "Manage the links to peers on this machine in other meshes" link,
      subcommand "firewall" "Manage workloads' firewalls and nftables tables in their namespaces" firewall
    ]
  where
    agentHelp = "Collect host addresses, and register and retire this host's mesh instances"

agent :: Parser Agent.Config
agent =
  Agent.Config
    <$> readArg "HEALTH-PORT" parsePort
    <*> arg "CLUSTERS"
    <*> many publicAddress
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
    [ subcommand "up" "Create a workload's namespace, keys, port and declarations" $
        send Netd.Up,
      subcommand "down" "Remove a workload's namespace" $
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
    service = readArg "SERVICE" NS.parseService
    send request = Netd.request . request <$> service

dnsTransport :: Parser (IO ())
dnsTransport =
  subcommands
    [ subcommand "prepare-zones" "Create missing zone files before CoreDNS reads its views" (pure Server.prepareDns),
      subcommand "create-dns" "Create the shared DNS namespace" $
        DnsTransport.createDns <$> arg "RULES",
      subcommand "configure-dns" "Configure the DNS namespace and apply its firewall" $
        DnsTransport.configureDns <$> arg "RULES",
      subcommand "remove-dns" "Remove the shared DNS namespace" (pure DnsTransport.removeDns),
      subcommand "create-link" "Connect a service to its DNS interface" $
        DnsTransport.createLink <$> arg "SERVICE" <*> arg "INVENTORY" <*> arg "STATE",
      subcommand "remove-link" "Remove a service's DNS link and firewall" $
        DnsTransport.removeLink <$> arg "SERVICE" <*> arg "INVENTORY" <*> arg "STATE"
    ]

publish :: Parser (IO ())
publish =
  subcommands
    [ subcommand "create-link" "Connect a workload to the host for its published ports" $
        Publish.createLink <$> arg "SERVICE" <*> arg "INVENTORY" <*> arg "STATE",
      subcommand "remove-link" "Remove a workload's publish link and firewall" $
        Publish.removeLink <$> arg "SERVICE" <*> arg "INVENTORY" <*> arg "STATE"
    ]

link :: Parser (IO ())
link =
  subcommands
    [ subcommand "create" "Create or update the link between two workloads" $
        Link.createLink <$> arg "PROFILE",
      subcommand "remove" "Remove the link between two workloads" $
        Link.removeLink <$> arg "PROFILE"
    ]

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
