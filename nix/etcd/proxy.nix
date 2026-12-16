top: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  inherit (top.idr-lib) hardening;
  physical = config.idr.network.physical.units;
  cfg = config.idr.etcd;
  proxies = lib.filterAttrs (_: proxy: proxy.enable) cfg.proxy;
  address = name: top.idr-lib.mkLocalIPv6 "idr-etcd-proxy-${name}";
  interface = "idr-etcd-proxy";
  # Only privileged processes may bind it, so no local process can take it over
  # while the proxy is down.
  port = "1023";
  deviceUnit = "sys-subsystem-net-devices-${utils.escapeSystemdPath interface}.device";
  trusting = lib.filterAttrs (_: proxy: proxy.caCert != null || (collecting && proxy.caBundle != null)) proxies;
  # What the proxy trusts: the configured certificate, and those before it
  # while an endpoint still needs them. See trust.nu.
  trust = pkgs.writers.writeNu "idr-etcd-trust" (builtins.readFile ./trust.nu);
  trustState = name: "/var/lib/idr-etcd-trust/idr-etcd-proxy-${name}";
  # One at a time: a check of the endpoints, or a start with another
  # configuration.
  trustLock = import ./certificate-lock.nix {inherit lib pkgs;} "trust-proxy" (lib.attrNames trusting);
  collecting = config.idr.telemetry.collecting or false;
  metricsDirectory = name: "idr-etcd-trust-proxy-${name}";
  metricsFile = name: "/run/${metricsDirectory name}/metrics.prom";
in {
  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && proxies != {}) {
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

      # Keep the usual local address available to host clients while the
      # actual proxy dials its upstreams from the uplink namespace.
      systemd.sockets = lib.mkIf physical.enabled (lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-etcd-local-${name}" {
          wantedBy = ["sockets.target"];
          listenStreams = ["[${address name}]:${port}"];
          socketConfig.FreeBind = true;
        })
      proxies);

      systemd.tmpfiles.rules = trustLock.files;
      systemd.services =
        lib.mapAttrs' (name: proxy:
          lib.nameValuePair "idr-etcd-proxy-${name}" (physical.client {
            description = "etcd gRPC proxy ${name}";
            wantedBy = ["multi-user.target"];
            stopIfChanged = false;
            requires = [deviceUnit] ++ lib.optional physical.enabled "idr-etcd-proxy-addresses.service";
            after = [deviceUnit "network.target"] ++ lib.optional physical.enabled "idr-etcd-proxy-addresses.service";
            path = [pkgs.coreutils];
            # grpc-proxy's --cacert also checks an absent client certificate. Use Go's trust store.
            environment = lib.optionalAttrs (proxy.caCert != null || proxy.caBundle != null) {
              SSL_CERT_FILE =
                if proxy.caBundle != null
                then "${proxy.caBundle}"
                else "${trustState name}/trust.pem";
              # Nothing else: Go would add the certificates of the system's
              # directories.
              SSL_CERT_DIR = "/var/empty";
            };
            serviceConfig = hardening.network {
              Type = "notify";
              ExecStartPre =
                if proxy.caCert != null
                then "+" + utils.escapeSystemdExecArgs (trustLock.command name ++ [trust "prepare" (trustState name) "${proxy.caCert}"])
                # A bundle already holds all authorized roots, including after an emergency replacement.
                else "+${lib.getExe' pkgs.coreutils "rm"} --recursive --force ${trustState name}";
              Restart = "on-failure";
              RestartSec = "5s";
              AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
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
                  # A member that loses its power or network closes no
                  # connection. Give it up soon, not when TCP does.
                  "--dial-keepalive-time=10s"
                  "--dial-keepalive-timeout=5s"
                ]
                ++ proxy.extraArgs);
            };
          }))
        proxies
        // lib.optionalAttrs physical.enabled ({
            idr-etcd-proxy-addresses = physical.service {
              description = "Local etcd proxy addresses in physical";
              # A stop takes every proxy down with it.
              stopIfChanged = false;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.mapAttrsToList (name: _: "${pkgs.iproute2}/bin/ip -6 addr replace ${address name}/128 dev lo nodad") proxies;
              };
            };
          }
          // lib.mapAttrs' (name: _:
            lib.nameValuePair "idr-etcd-local-${name}" (physical.service {
              description = "Connect host clients to the local etcd proxy ${name}";
              requires = ["idr-etcd-proxy-${name}.service"];
              after = ["idr-etcd-proxy-${name}.service"];
              serviceConfig = hardening.network {
                PrivateUsers = true;
                ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${name}.etcd.internal:${port}";
              };
            }))
          proxies)
        // lib.mapAttrs' (name: proxy:
          lib.nameValuePair "idr-etcd-trust-proxy-${name}" (physical.client {
            description = "Check the certificates of etcd proxy ${name}";
            path = [pkgs.coreutils pkgs.openssl config.systemd.package];
            serviceConfig = hardening.network {
              Type = "oneshot";
              DynamicUser = false;
              ReadWritePaths = lib.optional (proxy.caCert != null) "-${trustState name}";
              ExecStart = utils.escapeSystemdExecArgs (trustLock.command name
                ++ (
                  if proxy.caBundle != null
                  then [trust "observe" "${proxy.caBundle}"]
                  else [trust "settle" (trustState name) "${proxy.caCert}"]
                )
                ++ ["idr-etcd-proxy-${name}.service" (lib.optionalString collecting (metricsFile name))]
                ++ map (endpoint: "${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") proxy.endpoints);
              # Kept after a run, for the metrics in it.
              RuntimeDirectory = lib.mkIf collecting (metricsDirectory name);
              RuntimeDirectoryPreserve = lib.mkIf collecting true;
            };
          }))
        trusting;
      systemd.timers = lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-etcd-trust-proxy-${name}" {
          description = "Check the certificates of etcd proxy ${name}";
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "2min";
            OnUnitActiveSec = "5min";
          };
        })
      trusting;
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && proxies != {}) {
      idr.telemetry.sources.idr-etcd = {
        units =
          lib.concatMap (name:
            ["idr-etcd-proxy-${name}.service"]
            ++ lib.optionals physical.enabled ["idr-etcd-local-${name}.socket" "idr-etcd-local-${name}.service"])
          (lib.attrNames proxies)
          ++ lib.optional physical.enabled "idr-etcd-proxy-addresses.service"
          ++ lib.concatMap (name: ["idr-etcd-trust-proxy-${name}.service" "idr-etcd-trust-proxy-${name}.timer"]) (lib.attrNames trusting);
        # One definition each: proxies whose names become alike conflict
        # instead of one hiding the other.
        metrics = lib.mkMerge (map (name: {
          "trust-${builtins.replaceStrings ["@" "."] ["_" "_"] name}" = {
            format = "prometheus";
            file = metricsFile name;
          };
        }) (lib.attrNames trusting));
        alerts.idr-etcd-trust = lib.mkIf (trusting != {}) {
          rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix).trust;
        };
      };
    }))
  ];
}
