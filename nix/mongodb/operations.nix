{
  top,
  arbiter,
}: {
  lib,
  config,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.mongodb;
  unit = config.systemd.unitName;
  inherit (cfg) exporter backup;
  pbm = top.self.packages.${system}.percona-backup-mongodb;
  settings = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "${unit}-pbm";
    settings = backup.settings;
  };
  # A router's logins are stored on the config servers, next to theirs.
  monitor = "idr-monitor" + lib.optionalString (config.idr.mesh.enable && cfg.settings ? sharding.configDB) "-${config.idr.mesh.id}";
  scheduled = backup.schedule != null;
  runtime = "mongodb/${unit}-backup";
  option = type: default: description: mkOption {inherit type default description;};
  password = description: option (types.nullOr top.idr-lib.types.secret) null description;
  # Both upstream tools accept their credentials through their environment.
  runner = pkgs.writers.writeNu "mongodb-tool" ''
    def --wrapped main [name: string, program: string, ...args: string] {
      let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join password) | decode utf-8 | str trim --right --char "\n"
      if $name == "monitor" {
        with-env {MONGODB_USER: ${monitor}, MONGODB_PASSWORD: $password} {
          exec $program ...$args
        }
      } else {
        if $name == "agent" {
          # The agent exits while the member is in neither the primary nor the secondary state.
          while (try { (open /run/idr-mesh-readiness/${unit}/status.json).ready } catch { false }) != true { sleep 1sec }
        }
        let uri = $"mongodb://idr-backup:($password | url encode --all)@127.0.0.1:${toString cfg.settings.net.port}/?authSource=admin"
        with-env {PBM_MONGODB_URI: $uri} {
          if ($args | first 1) == ["backup"] {
            # A new agent reports its storage check after the resync.
            # Wait before submitting the snapshot, never retry a submitted backup.
            for attempt in 1..30 {
              let status = try { ^$program status --sections cluster --out json | from json | get cluster } catch { [] }
              if ($status | is-not-empty) and ($status | all {|rs| $rs.nodes | any {|node| $node.ok } }) { break }
              sleep 2sec
            }
          }
          exec $program ...$args
        }
      }
    }
  '';
  run = "${runner} backup ${lib.getExe' pbm "pbm"}";
  exporterProgram = lib.getExe pkgs.prometheus-mongodb-exporter;
  # collstats and indexstats report no collection without it.
  collectors = "--discovering-mode ${lib.escapeShellArgs (map (name: "--collector.${name}") exporter.collectors)}";
  # The exporter parses all of its flags before it prints its version.
  collectorsExist = pkgs.runCommand "mongodb-exporter-collectors" {} "${exporterProgram} ${collectors} --version > $out";
  credentials = secret: "password:${toString secret.path}";
  # The main unit also wants all of its mesh helpers on each start. Ask the
  # start's own job: a later start keeps the TRIGGER_UNIT of an earlier one.
  triggered = pkgs.writers.writeNu "mongodb-snapshot-triggered" ''
    def main [] {
      let job = ^${lib.getExe' systemdPackage "systemctl"} show --property=Job --value ${unit}-backup.service | str trim
      let trigger = ^${lib.getExe' systemdPackage "busctl"} --json=short get-property org.freedesktop.systemd1 $"/org/freedesktop/systemd1/job/($job)" org.freedesktop.systemd1.Job ActivationDetails | from json | get data
      if ($trigger | is-empty) { exit 1 }
    }
  '';
  # A schedule without the mesh is refused, and has no cluster to report.
  monitored = config.idr.telemetry.collecting && scheduled && !arbiter && config.idr.mesh.enable;
  cluster = lib.removeSuffix "::" (top.idr-lib.envoySourceRange config.idr.mesh).address_prefix;
  # Apart from the runtime directory, which holds the storage credentials. The
  # persistent timer remembers its trigger over a reset of the root filesystem,
  # so the status of the run that it started must outlast the reset too.
  state = "idr-mongodb-${unit}-backup";
  reporting = lib.optionalString monitored (builtins.readFile ../telemetry/scheduled-backup.nu + "\n");
  report = event: lib.optionalString monitored ''scheduled-backup $env.STATE_DIRECTORY "mongodb" ${builtins.toJSON cluster} ${event}'';
  reporter = pkgs.writers.writeNu "mongodb-snapshot-report" (reporting
    + ''
      def main [event: string] {
        ${report "$event"}
      }
    '');
  timer = pkgs.writers.writeNu "mongodb-snapshot" (reporting
    + ''
      # Null while the mesh has not decided, or its report has expired.
      def holds-lease [] {
        try {
          let lease = open /run/idr-mesh/leases/mongodb-backup.json
          if $lease.version == 1 and $lease.until * 1_000_000_000 > (date now | into int) { $lease.held }
        }
      }

      def main [] {
        ${report ''"due"''}
        # A backup missed while the machine was off is due once MongoDB answers.
        # The mesh decides on the lease only after that, once the member is ready.
        mut held = holds-lease
        for _ in 1..30 {
          if $held != null { break }
          sleep 1sec
          $held = holds-lease
        }
        ${lib.optionalString monitored "if $held == false { ${report ''"standby"''} }"}
        if $held != true { exit 1 }
        ${report ''"start"''}
        ^${lib.head config.idr.mesh.declarations.mongodb-backup.check} ...${builtins.toJSON (lib.tail config.idr.mesh.declarations.mongodb-backup.check)}
      }
    '');
in {
  imports = [
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.backupStatus = lib.mkIf monitored "/var/lib/private/${state}";};})
  ];
  options.idr.mongodb = {
    exporter = {
      password = password "Set a dedicated monitoring password to collect MongoDB metrics.";
      port = option types.port 9216 "Prometheus exporter port on loopback.";
      collectors = option (types.listOf types.str) ["replicasetstatus"] "Collectors that the exporter runs, each named as in its `--collector.<name>` flag. The default reports the members' state, health and replication progress. `diagnosticdata` adds the server's own metrics, such as connections, operations and cache use: about 7000 series per member. `pbm` reports the backup agents and snapshots, and lets the exporter's login read the `admin` database, where PBM keeps its configuration with the storage credentials. Select `pbm` on every member of a replica set or on none.";
    };
    backup = {
      password = password "Set a dedicated password for the privileged Percona Backup for MongoDB login to run an agent.";
      settings = option (types.attrsOf
        (top.idr-lib.types.jsonMergedBy {
          key = _: null;
          atomTypes = [top.idr-lib.types.settingsSecret];
        }).json) {} "PBM configuration, including storage and point-in-time recovery settings, applied before each scheduled snapshot.";
      schedule = option (types.nullOr types.str) null "Calendar schedule for logical backups, set on one replica set per cluster.";
    };
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !scheduled || (backup.password != null && backup.settings ? storage);
          message = "A MongoDB backup schedule requires backup.password and backup.settings.storage.";
        }
        {
          assertion = backup.password == null || cfg.settings ? replication.replSetName;
          message = "Run PBM agents on replica set members.";
        }
      ];
    }
    (lib.mkIf (exporter.password != null) {
      idr.mongodb.users.${monitor} = {
        inherit (exporter) password;
        roles =
          [
            "clusterMonitor"
            {
              role = "read";
              db = "local";
            }
          ]
          # PBM keeps its configuration and the list of backups there.
          ++ lib.optional (lib.elem "pbm" exporter.collectors) {
            role = "read";
            db = "admin";
          };
      };
    })
    # An arbiter stores no logins, so an exporter there could only report it down.
    (lib.mkIf (exporter.password != null && !arbiter) {
      idr.mesh.units = lib.optional config.idr.mesh.enable "exporter";
      idr.network.units = lib.optional (!config.idr.mesh.enable) "exporter";
      idr.telemetry = lib.mkMerge [
        {
          metrics.mongodb = {
            format = "prometheus";
            tcp = {
              unit = "exporter";
              address = "127.0.0.1";
              inherit (exporter) port;
              path = "/metrics";
            };
          };
        }
        (lib.mkIf config.idr.telemetry.collecting (import ./alerts.nix {
          inherit lib unit;
          replicaSet = cfg.settings ? replication.replSetName && lib.elem "replicasetstatus" exporter.collectors;
          # A generated name is not known here. Anything but a number can be a
          # secret's reference, which must not reach a label.
          delay = let
            name = config.idr.mesh.instanceName;
            seconds =
              if lib.isString name
              then cfg.memberSettings.${name}.secondaryDelaySecs or 0
              else 0;
          in
            if lib.isInt seconds && seconds > 0
            then seconds
            else 0;
        }))
      ];
      idr.secrets-restarts-units.exporter = [exporter.password.restartTarget];
      systemd.services.exporter = {
        description = "MongoDB metrics of ${unit}";
        wantedBy = lib.optional (!config.idr.mesh.enable) "${unit}.service";
        partOf = lib.optional (!config.idr.mesh.enable) "${unit}.service";
        after = ["${unit}.service"];
        restartTriggers = [collectorsExist];
        serviceConfig = {
          DynamicUser = true;
          LoadCredential = [(credentials exporter.password)];
          ExecStart = "${runner} monitor ${exporterProgram} --mongodb.uri=mongodb://127.0.0.1:${toString cfg.settings.net.port}/admin --web.listen-address=127.0.0.1:${toString exporter.port} ${collectors}";
          Restart = "always";
          RestartSec = 10;
        };
      };
    })
    (lib.mkIf (backup.password != null) {
      idr.mongodb.users.idr-backup = {
        inherit (backup) password;
        roles = ["backup" "restore" "clusterMonitor" "readWriteAnyDatabase" "idr-pbm"];
      };
    })
    # An arbiter has no data to back up. It must not take the backup's lease.
    (lib.mkIf (backup.password != null && !arbiter) {
      idr.mesh.units = ["pbm"];
      idr.secrets-restarts-units.pbm = [backup.password.restartTarget];
      systemd.services.pbm = {
        description = "PBM agent of ${unit}";
        after = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          LoadCredential = [(credentials backup.password)];
          ExecStart = "${runner} agent ${lib.getExe' pbm "pbm-agent"}";
          Restart = "always";
          RestartSec = 10;
        };
      };
    })
    (lib.mkIf (scheduled && !arbiter) {
      idr.mesh.units = ["backup"];
      idr.mesh.declarations.mongodb-backup = {
        file = settings.placeholders;
        secrets = settings.secrets;
        lease = "mongodb-backup";
      };
      idr.secrets-used = settings.secrets;
      systemd.services.backup = {
        description = "Logical backup of ${unit}";
        after = ["${unit}.service"];
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          Restart = "no";
          RuntimeDirectory = runtime;
          LoadCredential = [(credentials backup.password)] ++ settings.credentials;
          ExecCondition = ["+${triggered}" timer];
          ExecStartPre = settings.render "/run/${runtime}/settings.json";
          ExecStart = ["${run} config --wait --file=/run/${runtime}/settings.json" "${run} backup --type=logical --wait"];
          TimeoutStartSec = "infinity";
        };
      };
      systemd.timers.backup = {
        wantedBy = ["${unit}.service"];
        partOf = ["${unit}.service"];
        timerConfig = {
          OnCalendar = backup.schedule;
          Persistent = true;
        };
      };
    })
    (lib.mkIf monitored {
      idr.telemetry = {
        metrics.backup = {
          format = "prometheus";
          file = "/var/lib/${state}/backup.prom";
        };
        alerts = import ../telemetry/scheduled-backup.nix {
          inherit lib unit cluster;
          prefix = "mongodb";
          product = "MongoDB";
        };
      };
      systemd.services.backup.serviceConfig = {
        StateDirectory = state;
        StateDirectoryMode = "0700";
        ExecStartPost = ["-${reporter} success"];
        # Also after a failed condition, such as the declaration's check.
        ExecStopPost = ["-${reporter} stop"];
      };
    })
  ];
}
