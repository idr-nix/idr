top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types) secret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.gost;
  unit = config.systemd.unitName;
  runtime = "idr-gost-${unit}";
  file = "/run/${runtime}/gost.json";
  collecting = config.idr.telemetry.collecting;
  listener = "127.0.0.1:${toString cfg.port}";
  upstream = let
    parts = builtins.match "http://([A-Za-z0-9._-]+|[[]([[:xdigit:]:.]+)[]])(:([1-9][0-9]{0,4}))?/?" cfg.upstream;
    ipv6 = lib.elemAt parts 1;
    port = lib.defaultTo "80" (lib.elemAt parts 3);
  in
    if parts == null || (ipv6 != null && !top.idr-lib.isIPv6 ipv6) || lib.toInt port > 65535
    then throw "idr.gost.upstream on ${unit} needs an HTTP proxy URL such as http://proxy.mesh:3128. Supply credentials separately in idr.gost.connector.auth."
    else "${lib.head parts}:${port}";

  # A GOST chain with no matching node dials the destination directly.
  # Keep the single proxy node unconditional, including after a dial failure.
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = runtime;
    settings = {
      services = [
        {
          name = "socks";
          addr = listener;
          listener.type = "tcp";
          handler = {
            type = "socks5";
            chain = "upstream";
          };
        }
      ];
      chains = [
        {
          name = "upstream";
          hops = [
            {
              name = "proxy";
              nodes = [
                {
                  name = "proxy";
                  addr = upstream;
                  connector = cfg.connector // {type = "http";};
                  dialer.type = "tcp";
                }
              ];
            }
          ];
        }
      ];
      metrics = lib.optionalAttrs collecting {addr = "127.0.0.1:${toString cfg.metricsPort}";};
      log.level = "warn";
    };
  };

  # Opening a connection without a SOCKS handshake logs a protocol error.
  wait = pkgs.writers.writeNu "wait-for-gost" ''
    def main [pid: int, address: string] {
      while ($"/proc/($pid)" | path exists) {
        if (^${lib.getExe' pkgs.iproute2 "ss"} -Hnltp $"src ($address)" | str contains $"pid=($pid),") { return }
        sleep 100ms
      }
      exit 1
    }
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.telemetry ./alerts.nix];

  options.idr.gost = {
    package = mkOption {
      type = types.package;
      default = pkgs.gost;
      defaultText = lib.literalExpression "pkgs.gost";
      description = "GOST package to run.";
    };
    upstream = mkOption {
      type = types.nonEmptyStr;
      example = "http://cccccccccccc.mesh:3128";
      description = "URL of the HTTP CONNECT proxy, with its host and optional port.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 1080;
      description = "TCP port of the SOCKS5 listener on 127.0.0.1.";
    };
    metricsPort = mkOption {
      type = types.ints.between 1 65535;
      default = 9385;
      description = "Loopback port for Prometheus metrics when a collector runs.";
    };
    connector.auth = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          username = mkOption {
            type = types.either types.nonEmptyStr secret;
            description = "HTTP proxy username, or a secret when the username is generated.";
          };
          password = mkOption {
            type = secret;
            description = "HTTP proxy password.";
          };
        };
      });
      default = null;
      description = ''
        Basic credentials for GOST's upstream HTTP connector.
        Every process in the namespace can use this access through the
        loopback listener without supplying credentials.
      '';
    };
    connector.metadata.timeout = mkOption {
      type = types.nonEmptyStr;
      default = "15s";
      description = "GOST timeout for the HTTP CONNECT exchange, as a Go duration.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !collecting || cfg.port != cfg.metricsPort;
        message = "Use different idr.gost.port and idr.gost.metricsPort on ${unit}.";
      }
    ];
    idr.secrets-used = rendered.secrets;
    idr.secrets-restarts = rendered.restartTargets;
    idr.telemetry.metrics.gost = {
      format = "prometheus";
      tcp.port = cfg.metricsPort;
    };
    process.argv = [(lib.getExe cfg.package) "-C" file];
    systemd.service = {
      description = "GOST SOCKS5 adapter ${unit}";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        # GOST generates a fallback TLS certificate even for TCP listeners.
        WorkingDirectory = "/run/${runtime}";
        UMask = "0077";
        LoadCredential = rendered.credentials;
        ExecStartPre = rendered.render file;
        ExecStartPost = "${wait} $MAINPID ${listener}";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        # The API can read the configuration and trace logs include proxy credentials.
        UnsetEnvironment = ["GOST_API" "GOST_PROFILING" "GOST_METRICS" "GOST_LOGGER_LEVEL"];
        Restart = "always";
        RestartSec = "2s";
      };
    };
  };
}
