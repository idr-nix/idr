# While the machine collects, the network statistics of physical and of the
# root namespace for the source network. A collector runs in a namespace of
# its own and sees only that one's interfaces.
{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  units = import ./units.nix {inherit config lib;};
  collecting = config.idr.telemetry.collecting or false;
  address = "127.0.0.1";
  collectors = ["netdev" "netclass" "netstat" "sockstat" "conntrack" "bonding"];
  # Ports below 1024, which PID 1 binds for the exporters: no unprivileged
  # process can take one while its socket is down.
  exporters =
    lib.optionalAttrs units.enabled {
      physical = {
        port = 1010;
        inherit (units) service socket;
      };
    }
    // {
      root = {
        port = 1011;
        service = lib.id;
        socket = lib.id;
      };
    };
  unitOf = namespace: "idr-network-exporter-${namespace}";
in {
  config = lib.mkMerge [
    (lib.mkIf collecting {
      assertions = [
        {
          assertion = let
            start = config.boot.kernel.sysctl."net.ipv4.ip_unprivileged_port_start" or null;
          in
            start == null || lib.toInt (toString start) >= 1024;
          message = "idr.telemetry.sources.network: keep net.ipv4.ip_unprivileged_port_start at 1024 or more, so that only privileged processes can bind the ports of its exporters: ${lib.concatMapStringsSep ", " (exporter: toString exporter.port) (lib.attrValues exporters)}.";
        }
      ];

      systemd.sockets = lib.mapAttrs' (namespace: exporter:
        lib.nameValuePair (unitOf namespace) (exporter.socket {
          description = "Network statistics of the ${namespace} namespace";
          wantedBy = ["sockets.target"];
          listenStreams = ["${address}:${toString exporter.port}"];
        }))
      exporters;

      systemd.services = lib.mapAttrs' (namespace: exporter:
        lib.nameValuePair (unitOf namespace) (exporter.service {
          description = "Network statistics of the ${namespace} namespace";
          requires = ["${unitOf namespace}.socket"];
          after = ["${unitOf namespace}.socket"];
          # A deployment that changes an exporter restarts it and keeps its
          # socket: stopped first, the socket would go down with it.
          stopIfChanged = false;
          serviceConfig = {
            ExecStart = lib.concatStringsSep " " ([
                (lib.getExe' pkgs.prometheus-node-exporter "node_exporter")
                "--web.systemd-socket"
                "--web.disable-exporter-metrics"
                "--collector.disable-defaults"
              ]
              ++ map (collector: "--collector.${collector}") collectors);
            DynamicUser = true;
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            # Interfaces are read over rtnetlink; the listening socket is
            # passed in.
            RestrictAddressFamilies = ["AF_NETLINK"];
            UMask = "0077";
            PrivateDevices = true;
            ProtectClock = true;
            ProtectControlGroups = true;
            ProtectHome = true;
            ProtectHostname = true;
            ProtectKernelLogs = true;
            ProtectKernelModules = true;
            ProtectKernelTunables = true;
            # Not ProcSubset=pid: the collectors read /proc/net and /proc/sys/net.
            ProtectProc = "invisible";
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            RestrictNamespaces = true;
            RestrictRealtime = true;
            SystemCallArchitectures = "native";
            SystemCallErrorNumber = "EPERM";
            SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
          };
        }))
      exporters;
    })
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry = lib.mkIf collecting {
        sources.network = {
          units = lib.concatMap (namespace: ["${unitOf namespace}.socket" "${unitOf namespace}.service"]) (lib.attrNames exporters);
          metrics =
            lib.mapAttrs (namespace: exporter: {
              format = "prometheus";
              tcp = {
                inherit address;
                inherit (exporter) port;
                unit = "${unitOf namespace}.service";
              };
            })
            exporters;
        };
        unitNamespaces = lib.mkIf units.enabled {"${unitOf "physical"}.service" = units.path;};
      };
    })
  ];
}
