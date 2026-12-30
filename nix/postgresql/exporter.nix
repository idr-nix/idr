top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ./shared.nix {inherit top lib config systemdPackage;}) pkgs unit exporterRole exporterSocket;
  cfg = config.idr.postgresql;
  inherit (cfg) exporter;
  mesh = config.idr.mesh.enable;
  user = "pgx-${top.idr-lib.shortHash 16 unit}";
  socket = "/run/${user}";
  own = ''source=${builtins.toJSON unit},endpoint="exporter"'';
  server = "PostgreSQL {{ $labels.source }} on {{ $labels.machine }}";
  alerts = {
    IdrPostgresqlExporterFailed = {
      expr = "pg_up{${own}} == 0 or pg_exporter_last_scrape_error{${own}} > 0 or pg_scrape_collector_success{${own}} == 0";
      for = "2m";
      annotations.summary = "${server} is unavailable to its exporter or a collector failed.";
    };
    IdrPostgresqlConnectionsHigh = {
      expr = "sum without (datid, datname) (pg_stat_database_numbackends{${own}}) > 0.8 * pg_settings_max_connections{${own}}";
      for = "5m";
      annotations.summary = "${server} is using over 80% of its connection limit.";
    };
    IdrPostgresqlDeadlocks = {
      expr = "increase(pg_stat_database_deadlocks{${own}}[10m]) > 0";
      annotations.summary = "${server} detected a deadlock in {{ $labels.datname }}.";
    };
    IdrPostgresqlExporterCost = {
      expr = "scrape_duration_seconds{${own}} > 5 or rate(process_cpu_seconds_total{${own}}[5m]) > 0.2";
      for = "5m";
      annotations.summary = "The exporter of ${server} takes over five seconds per scrape or uses over a fifth of a CPU.";
    };
  };
in {
  options.idr.postgresql.exporter = {
    enable = lib.mkEnableOption "PostgreSQL metrics over a private socket on each member";
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 9187;
      description = "Loopback HTTP port for the PostgreSQL exporter in this member's network namespace.";
    };
  };

  config = lib.mkIf exporter.enable {
    assertions = [
      {
        assertion = exporter.port != cfg.port && (!mesh || exporter.port != cfg.patroni.apiPort);
        message = "Use a separate loopback port for idr.postgresql.exporter on ${unit}.";
      }
      {
        assertion = !(cfg.roles ? ${exporterRole});
        message = "PostgreSQL on ${unit} reserves role ${exporterRole} for its exporter.";
      }
    ];

    idr.postgresql.patroni.settings.postgresql = {
      pg_ident = lib.mkBefore ["idr_exporter ${user} ${exporterRole}"];
      pg_hba = lib.mkBefore [
        "local postgres ${exporterRole} peer map=idr_exporter"
        "local all ${exporterRole} reject"
        "host all ${exporterRole} all reject"
      ];
    };

    # Bind only the directory with the second socket. The server replaces
    # the socket itself on a restart under Patroni. The private parent
    # keeps it inaccessible to other users on the host.
    systemd.service.serviceConfig = {
      # Peer authentication needs the exporter's host UID.
      PrivateUsers = false;
      ExecStartPre = [
        "${pkgs.coreutils}/bin/install -d -m 0700 ${dirOf exporterSocket}"
        "${pkgs.coreutils}/bin/install -d -m 0711 ${exporterSocket}"
      ];
    };
    idr.mesh.units = lib.optional mesh "exporter";
    idr.network.units = lib.optional (!mesh) "exporter";
    systemd.services.exporter = {
      description = "PostgreSQL metrics of ${unit}";
      wantedBy = lib.optional (!mesh) "${unit}.service";
      after = ["${unit}.service"];
      partOf = ["${unit}.service"];
      environment.DATA_SOURCE_NAME = "host=${socket} port=${toString cfg.port} dbname=postgres user=${exporterRole} application_name=idr-postgres-exporter sslmode=disable";
      serviceConfig = {
        DynamicUser = true;
        User = user;
        BindReadOnlyPaths = ["${exporterSocket}:${socket}"];
        AmbientCapabilities = lib.optional (exporter.port < 1024) "CAP_NET_BIND_SERVICE";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET"];
        IPAddressDeny = "any";
        IPAddressAllow = ["localhost"];
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe pkgs.prometheus-postgres-exporter)
          "--config.file=${pkgs.writeText "postgres-exporter.yml" "{}"}"
          "--web.listen-address=127.0.0.1:${toString exporter.port}"
          "--no-collector.stat_statements.include_query"
        ];
        Restart = "always";
        RestartSec = 5;
      };
    };

    idr.telemetry = {
      metrics.exporter = {
        format = "prometheus";
        tcp = {
          unit = "exporter";
          inherit (exporter) port;
        };
      };
      alerts.idr-postgresql.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
  };
}
