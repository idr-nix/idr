top: {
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
  scheduled = backup.schedule != null;
  runtime = "mongodb/${unit}-backup";
  option = type: default: description: mkOption {inherit type default description;};
  password = description: option (types.nullOr top.idr-lib.types.secret) null description;
  # Both upstream tools accept their credentials through their environment.
  runner = pkgs.writers.writeNu "mongodb-tool" ''
    def --wrapped main [name: string, program: string, ...args: string] {
      let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join password) | decode utf-8 | str trim --right --char "\n"
      if $name == "monitor" {
        with-env {MONGODB_USER: idr-monitor, MONGODB_PASSWORD: $password} {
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
  credentials = secret: "password:${toString secret.path}";
  timer = pkgs.writers.writeNu "mongodb-snapshot" ''
    def main [] {
      # The main unit also wants all of its mesh helpers on each start.
      if ($env.TRIGGER_UNIT? | is-empty) { exit 1 }
      let lease = open /run/idr-mesh/leases/mongodb-backup.json
      if $lease.version != 1 or not $lease.held or $lease.until <= ((date now | into int) // 1000000000) { exit 1 }
      ^${lib.head config.idr.mesh.declarations.mongodb-backup.check} ...${builtins.toJSON (lib.tail config.idr.mesh.declarations.mongodb-backup.check)}
    }
  '';
in {
  imports = [top.self.modules.service.telemetry];
  options.idr.mongodb = {
    exporter = {
      password = password "Set a dedicated monitoring password to collect MongoDB metrics.";
      port = option types.port 9216 "Prometheus exporter port on loopback.";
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
      idr.mongodb.users.idr-monitor = {
        inherit (exporter) password;
        roles = [
          "clusterMonitor"
          {
            role = "read";
            db = "local";
          }
        ];
      };
      idr.mesh.units = ["exporter"];
      idr.telemetry.metrics.mongodb = {
        format = "prometheus";
        tcp = {
          unit = "exporter";
          address = "127.0.0.1";
          inherit (exporter) port;
          path = "/metrics";
        };
      };
      idr.secrets-restarts-units.exporter = [exporter.password.restartTarget];
      systemd.services.exporter = {
        description = "MongoDB metrics of ${unit}";
        after = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          LoadCredential = [(credentials exporter.password)];
          ExecStart = "${runner} monitor ${lib.getExe pkgs.prometheus-mongodb-exporter} --mongodb.uri=mongodb://127.0.0.1:${toString cfg.settings.net.port}/admin --web.listen-address=127.0.0.1:${toString exporter.port}";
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
    (lib.mkIf scheduled {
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
          ExecCondition = timer;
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
  ];
}
