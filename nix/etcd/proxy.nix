top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.idr.etcd;
  proxies = lib.filterAttrs (_: proxy: proxy.enable) cfg.proxy;
  address = name: top.idr-lib.mkLocalIPv6 "idr-etcd-proxy-${name}";
  interface = "idr-etcd-proxy";
  # Only privileged processes may bind it, so no local process can take it over
  # while the proxy is down.
  port = "1023";
  deviceUnit = "sys-subsystem-net-devices-${utils.escapeSystemdPath interface}.device";
  trusting = lib.filterAttrs (_: proxy: proxy.caCert != null) proxies;
  # What the proxy trusts: the configured certificate, and those before it
  # while an endpoint still needs them. See trust.nu.
  trust = pkgs.writers.writeNu "idr-etcd-trust" (builtins.readFile ./trust.nu);
  trustState = name: "/var/lib/idr-etcd-trust/idr-etcd-proxy-${name}";
  # One at a time: a check of the endpoints, or a start with another
  # configuration.
  locked = name: [(lib.getExe' pkgs.util-linux "flock") "/run/idr-etcd-trust-proxy-${name}.lock"];
  metricsFile = name:
    if cfg.metrics.textfileDirectory != null
    then "${cfg.metrics.textfileDirectory}/idr-etcd-trust-${name}.prom"
    else "";
in {
  config = lib.mkIf (cfg.enable && proxies != {}) {
    systemd.network = {
      enable = true;
      netdevs.${interface}.netdevConfig = {
        Name = interface;
        Kind = "dummy";
      };
      networks.${interface} = {
        matchConfig.Name = interface;
        address = lib.mapAttrsToList (name: _: "${address name}/128") proxies;
      };
    };
    networking.hosts = lib.mapAttrs' (name: _: lib.nameValuePair (address name) ["${name}.etcd.internal"]) proxies;

    systemd.services =
      lib.mapAttrs' (name: proxy:
        lib.nameValuePair "idr-etcd-proxy-${name}" {
          description = "etcd gRPC proxy ${name}";
          wantedBy = ["multi-user.target"];
          requires = [deviceUnit];
          after = [deviceUnit "network.target"];
          path = [pkgs.coreutils];
          # grpc-proxy's --cacert also checks an absent client certificate. Use Go's trust store.
          environment = lib.optionalAttrs (proxy.caCert != null) {
            SSL_CERT_FILE = "${trustState name}/trust.pem";
            # Nothing else: Go would add the certificates of the system's
            # directories.
            SSL_CERT_DIR = "/var/empty";
          };
          serviceConfig = {
            Type = "notify";
            ExecStartPre =
              if proxy.caCert != null
              then "+" + utils.escapeSystemdExecArgs (locked name ++ [trust "prepare" (trustState name) "${proxy.caCert}"])
              # With the system's trust, nothing of an earlier certificate is kept.
              else "+${lib.getExe' pkgs.coreutils "rm"} --recursive --force ${trustState name}";
            Restart = "on-failure";
            RestartSec = "5s";
            DynamicUser = true;
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
            CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
            ExecStart = lib.escapeShellArgs ([
                "${proxy.package}/bin/etcd"
                "grpc-proxy"
                "start"
                "--endpoints"
                (lib.concatMapStringsSep "," (endpoint: "https://${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") proxy.endpoints)
                "--listen-addr"
                "[${address name}]:${port}"
                "--advertise-client-url"
                "http://${name}.etcd.internal:${port}"
              ]
              ++ proxy.extraArgs);
          };
        })
      proxies
      // lib.mapAttrs' (name: proxy:
        lib.nameValuePair "idr-etcd-trust-proxy-${name}" {
          description = "Forget replaced certificates of etcd proxy ${name}";
          path = [pkgs.coreutils pkgs.openssl config.systemd.package];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = utils.escapeSystemdExecArgs (locked name
              ++ [trust "settle" (trustState name) "${proxy.caCert}" "idr-etcd-proxy-${name}.service" (metricsFile name)]
              ++ map (endpoint: "${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") proxy.endpoints);
          };
        })
      trusting;
    systemd.timers = lib.mapAttrs' (name: _:
      lib.nameValuePair "idr-etcd-trust-proxy-${name}" {
        description = "Forget replaced certificates of etcd proxy ${name}";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "5min";
        };
      })
    trusting;
  };
}
