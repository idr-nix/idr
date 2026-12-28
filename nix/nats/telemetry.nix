{
  top,
  jetstream,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  exporter = lib.getExe' pkgs.prometheus-nats-exporter "prometheus-nats-exporter";
  inherit (config.idr) mesh telemetry;
  cfg = config.idr.nats;
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="nats"'';
  server = "NATS {{ $labels.source }} on {{ $labels.machine }}";
  # A JetStream metadata group can span clusters connected by gateways or leaf nodes.
  extended = lib.any (key: lib.elem (lib.toLower key) ["gateway" "leaf" "leafnodes"]) (lib.attrNames cfg.settings);
  capacity = usage: limit: message: {
    expr = "gnatsd_varz_${usage}{${own}} > 0.8 * (gnatsd_varz_${limit}{${own}} > 0)";
    for = "5m";
    annotations.summary = "${server} is using over 80% of its ${message}.";
  };
  alerts =
    {
      IdrNatsUnhealthy = {
        # status_value also reports an unreachable server when the exporter still runs.
        expr = "up{${own}} == 0 or gnatsd_healthz_status_value{${own}} == 0";
        for = "2m";
        annotations.summary = "${server} failed its scrape or health check. Check the server and its JetStream replicas.";
      };
      IdrNatsSlowConsumers = {
        expr = "increase(gnatsd_varz_slow_consumers{${own}}[15m]) > 0";
        annotations.summary = "${server} detected slow consumers.";
      };
      IdrNatsConnectionsHigh = capacity "connections" "max_connections" "connection limit";
    }
    // lib.optionalAttrs jetstream {
      IdrNatsStorageHigh = capacity "jetstream_stats_storage" "jetstream_config_max_storage" "JetStream storage limit";
      IdrNatsMemoryHigh = capacity "jetstream_stats_memory" "jetstream_config_max_memory" "JetStream memory limit";
    }
    // lib.optionalAttrs (jetstream && cfg.cluster.enable && !extended) {
      # Multiple routes may lead to the same peer. Count distinct remote servers.
      IdrNatsMissingPeers = {
        expr = "gnatsd_varz_remotes{${own}} + 1 < gnatsd_varz_jetstream_meta_cluster_size{${own}}";
        for = "5m";
        annotations.summary = "${server} reaches fewer peers than the JetStream metadata group requires for full membership.";
      };
    };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  options.idr.nats.exporterPort = lib.mkOption {
    type = lib.types.ints.between 1 65535;
    default = 7777;
    description = "Loopback TCP port of the Prometheus exporter when a telemetry collector runs.";
  };
  config = lib.mkIf telemetry.collecting {
    idr.mesh.units = lib.optional mesh.enable "exporter";
    idr.network.units = lib.optional (!mesh.enable) "exporter";
    systemd.services.exporter = {
      description = "NATS metrics of ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      after = ["${unit}.service"];
      partOf = ["${unit}.service"];
      serviceConfig = {
        DynamicUser = true;
        AmbientCapabilities = lib.optional (cfg.exporterPort < 1024) "CAP_NET_BIND_SERVICE";
        ExecStart = "${exporter} -addr 127.0.0.1 -port ${toString cfg.exporterPort} -varz -healthz -use_internal_server_name http://127.0.0.1:${toString cfg.monitoringPort}";
        Restart = "always";
        RestartSec = 2;
      };
    };
    idr.telemetry = {
      metrics.nats = {
        format = "prometheus";
        tcp = {
          unit = "exporter";
          port = cfg.exporterPort;
        };
      };
      alerts.idr-nats.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
  };
}
