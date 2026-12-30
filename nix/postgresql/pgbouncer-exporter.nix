{
  top,
  name,
  bouncerUnit,
  statsUser,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  bouncer = config.idr.postgresql-client.${name}.pgbouncer;
  inherit (bouncer) exporter;
  unit = config.systemd.unitName;
  helper = "exporter-${bouncerUnit}";
  # All pools of this application share one set of rules. Each endpoint
  # remains a separate time series and alert.
  own = ''source=${builtins.toJSON unit},endpoint=~"pgbouncer-.+"'';
  pool = "{{ $labels.endpoint }} of {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = "${toString ./pgbouncer-exporter.nix}#${name}";
  imports = [top.self.modules.service.telemetry];

  config = lib.mkIf (bouncer.enable && exporter.enable) {
    idr.mesh.units = [helper];
    systemd.services.${helper} = {
      description = "PgBouncer metrics for ${name} on ${unit}";
      after = ["${unit}-${bouncerUnit}.service"];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        AmbientCapabilities = lib.optional (exporter.port < 1024) "CAP_NET_BIND_SERVICE";
        IPAddressDeny = "any";
        IPAddressAllow = ["localhost"];
        ExecStart = config.systemd.lib.escapeSystemdExecArgs [
          (lib.getExe pkgs.prometheus-pgbouncer-exporter)
          "--web.listen-address=127.0.0.1:${toString exporter.port}"
          "--pgBouncer.connectionString=postgres://${statsUser}@localhost:${toString bouncer.settings.pgbouncer.listen_port}/pgbouncer?sslmode=disable"
        ];
        Restart = "on-failure";
      };
    };
    idr.telemetry = {
      metrics.${bouncerUnit} = {
        format = "prometheus";
        tcp = {
          unit = helper;
          inherit (exporter) port;
        };
      };
      alerts.idr-pgbouncer.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrPgBouncerUnavailable = {
          expr = "pgbouncer_up{${own}} == 0";
          for = "2m";
          annotations.summary = "The exporter cannot read the statistics of ${pool}.";
        };
        IdrPgBouncerQueue = {
          expr = "pgbouncer_pools_client_maxwait_seconds{${own}} > 5 and pgbouncer_pools_client_waiting_connections{${own}} > 0";
          for = "2m";
          annotations.summary = "Clients of {{ $labels.database }} wait over five seconds for a connection in ${pool}.";
        };
        IdrPgBouncerExporterCost = {
          expr = "scrape_duration_seconds{${own}} > 5 or rate(process_cpu_seconds_total{${own}}[5m]) > 0.2";
          for = "5m";
          annotations.summary = "The exporter of ${pool} takes over five seconds per scrape or uses over a fifth of a CPU.";
        };
      };
    };
  };
}
