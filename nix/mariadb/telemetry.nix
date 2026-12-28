top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.mariadb;
  unit = config.systemd.unitName;

  generated = builtins.match "mdb-([0-9a-f]{12})" cfg.user;
  hash =
    if generated != null
    then lib.head generated
    else builtins.substring 0 12 (builtins.hashString "sha256" cfg.user);

  usedPorts =
    [cfg.port]
    ++ lib.optionals (cfg.galera.enable or false) [
      cfg.galera.ports.group
      cfg.galera.ports.ist
      cfg.galera.ports.sst
    ];

  # Without a file, the exporter would look for .my.cnf in its working directory.
  clientConfig = pkgs.writeText "mariadb-exporter.cnf" ''
    [client]
  '';

  own = ''source=${builtins.toJSON unit},endpoint="mariadb"'';
  files = ''source=${builtins.toJSON unit},endpoint="files"'';
  status = name: "mysql_global_status_${name}{${own}}";
  variable = name: "mysql_global_variables_${name}{${own}}";
  server = "MariaDB {{ $labels.source }} on {{ $labels.machine }}";

  # Machines can run a service of the same name with and without Galera, and
  # share its alert group. The expressions tell the modes apart, so that the
  # group is the same everywhere.
  alerts = {
    IdrMariadbUnavailable = {
      # The exporter still answers its scrape when it cannot query the server.
      expr = "mysql_up{${own}} == 0 or min without (collector) (mysql_exporter_collector_success{${own}}) == 0";
      for = "2m";
      annotations.summary = "${server} does not answer its metrics exporter. Check the server and the exporter's login.";
    };
    IdrMariadbConnectionsHigh = {
      expr = "${status "threads_connected"} > 0.8 * ${variable "max_connections"}";
      for = "5m";
      annotations.summary = "${server} is using over 80% of its connection limit.";
    };
    IdrMariadbConnectionsRefused = {
      expr = ''increase(mysql_global_status_connection_errors_total{${own},error=~"accept|internal|max_connections|select"}[15m]) > 0'';
      annotations.summary = "${server} refused connections ({{ $labels.error }}).";
    };
    IdrMariadbSlowQueries = {
      expr = "increase(${status "slow_queries"}[15m]) > 10 and increase(${status "slow_queries"}[15m]) > 0.01 * increase(${status "questions"}[15m])";
      for = "10m";
      annotations.summary = "Over 1% of the queries of ${server} take longer than long_query_time.";
    };
    IdrMariadbGaleraNotReady = {
      expr = "(${status "wsrep_ready"} == 0 or ${status "wsrep_connected"} == 0 or ${status "wsrep_cluster_status"} != 1) and ${variable "wsrep_on"} == 1";
      for = "2m";
      annotations.summary = "${server} is not ready in a primary Galera component and refuses queries. Check its peers and the cluster's quorum.";
    };
    IdrMariadbGaleraNotSynced = {
      expr = "${status "wsrep_local_state"} != 4 and ${status "wsrep_ready"} == 1";
      for = "30m";
      annotations.summary = "${server} has not been in sync with its Galera cluster for 30 minutes. Check for a slow state transfer or a desynchronized member.";
    };
    IdrMariadbGaleraMemberLost = {
      # Any size is valid, so compare the cluster with its own recent past.
      expr = "${status "wsrep_cluster_size"} < max_over_time(${status "wsrep_cluster_size"}[1h]) and ${status "wsrep_ready"} == 1";
      for = "10m";
      annotations.summary = "The Galera cluster of ${server} shrank to {{ $value }} members within the last hour. Check the missing member unless it was retired.";
    };
    IdrMariadbGaleraFlowControl = {
      expr = "rate(${status "wsrep_flow_control_paused_ns"}[5m]) / 1e9 > 0.1";
      for = "5m";
      annotations.summary = "Galera flow control pauses replication on ${server} for {{ $value | humanizePercentage }} of the time. Look for a slow member.";
    };
    IdrMariadbGaleraReceiveQueue = {
      expr = "avg_over_time(${status "wsrep_local_recv_queue"}[5m]) > 10";
      for = "10m";
      annotations.summary = "${server} applies replicated transactions slower than it receives them. On average {{ $value | humanize }} are waiting.";
    };
    IdrMariadbProvisionFailed = {
      expr = "idr_mariadb_provision_failures{${files}} > 0";
      for = "5m";
      annotations.summary = "${server} cannot apply {{ $value }} of its provisioning steps. Check the log of its provisioner.";
    };
    IdrMariadbProvisionSlow = {
      expr = "idr_mariadb_provision_last_pass_seconds{${files}} > 30 or rate(idr_mariadb_provision_seconds_total{${files}}[15m]) > 0.2";
      annotations.summary = "${server} takes over 30 seconds for a provisioning pass or spends a fifth of the time on them.";
    };
    IdrMariadbProvisionStalled = {
      # Standbys complete passes but never record a success, so its age says
      # nothing here. A cluster in which every member stands by goes unnoticed.
      expr = "sum without (status) (increase(idr_mariadb_provision_passes_total{${files}}[15m])) == 0";
      for = "10m";
      annotations.summary = "${server} has stopped completing provisioning passes. Check its provisioner for a blocked statement.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  options.idr.mariadb.telemetry = {
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 9104;
      description = ''
        Loopback TCP port of the Prometheus exporter when a telemetry collector
        runs. Servers that share a network namespace need different ports.
      '';
    };
    user = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      # Derived from the server's user, it stays the same when a database
      # keeps its user under a new mesh ID.
      default = "mdbx-${hash}";
      defaultText = lib.literalMD "`mdbx-` and the hash in `idr.mariadb.user`, or a hash of a custom user.";
      description = "Dynamic system user of the exporter, and its database login over the local socket.";
    };
  };

  config = lib.mkIf config.idr.telemetry.collecting {
    assertions = [
      {
        assertion = !lib.elem cfg.telemetry.port usedPorts;
        message = "Port ${toString cfg.telemetry.port} of the metrics exporter of MariaDB service ${unit} is also a port of the server. Set idr.mariadb.telemetry.port to a free port.";
      }
    ];

    idr.mesh.units = lib.optional mesh.enable "exporter";
    idr.network.units = lib.optional (!mesh.enable) "exporter";
    systemd.services.exporter = {
      description = "MariaDB metrics of ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      after = ["${unit}.service"];
      partOf = ["${unit}.service"];
      serviceConfig = {
        DynamicUser = true;
        User = cfg.telemetry.user;
        AmbientCapabilities = lib.optional (cfg.telemetry.port < 1024) "CAP_NET_BIND_SERVICE";
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe pkgs.prometheus-mysqld-exporter)
          "--config.my-cnf=${clientConfig}"
          "--mysqld.address=unix://${cfg.socket}"
          "--mysqld.username=${cfg.telemetry.user}"
          "--web.listen-address=127.0.0.1:${toString cfg.telemetry.port}"
          "--collect.global_status"
          "--collect.global_variables"
          "--no-collect.slave_status"
          "--no-collect.info_schema.innodb_cmp"
          "--no-collect.info_schema.innodb_cmpmem"
          "--no-collect.info_schema.query_response_time"
        ];
        Restart = "always";
        RestartSec = 2;
      };
    };

    idr.telemetry = {
      metrics.mariadb = {
        format = "prometheus";
        tcp = {
          unit = "exporter";
          inherit (cfg.telemetry) port;
        };
      };
      metrics.provision = {
        format = "prometheus";
        file = cfg.provision.metricsFile;
      };
      alerts.idr-mariadb.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
  };
}
