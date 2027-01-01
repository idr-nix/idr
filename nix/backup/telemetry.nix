# Metrics and alerts on the machine's backup jobs. server.nix applies it to a
# backup server, snapshots.nix to a machine with local snapshots alone.
top: {
  config,
  lib,
  pkgs,
  # Whether idr-backup is a modular service here, rather than a host source.
  server,
  sanoid,
  # The units of the replication jobs, without suffix, by target.
  replication ? {},
}: let
  file = "/run/idr-backup-metrics/backup.prom";
  units = ["idr-backup-metrics.service" "idr-backup-metrics.timer"];
  # The targets come from deploy metadata: where Sanoid runs, this leaves them
  # out of the modular service inventory used to evaluate that metadata.
  monitored = (config.idr.telemetry.collecting or false) && (sanoid || replication != {});
  jobs = lib.mapAttrsToList (name: unit: {inherit name unit;}) (replication // lib.optionalAttrs sanoid {sanoid = "sanoid";});
  declared = {
    metrics.backup = {
      format = "prometheus";
      inherit file;
    };
    alerts =
      {idr-backup.rules = overridable rules.metrics;}
      // lib.optionalAttrs sanoid {
        idr-backup-logs = {
          language = "logql";
          rules = overridable rules.logs;
        };
      };
  };
  rules = import ./alerts.nix {inherit lib;};
  overridable = lib.mapAttrsRecursive (_: lib.mkDefault);
  report = pkgs.writers.writeNu "idr-backup-metrics" (builtins.readFile ./telemetry.nu);
in
  lib.mkMerge [
    (
      if server
      then {
        system.services.idr-backup.idr.telemetry = lib.mkIf monitored declared;
        idr.telemetry.helperUnits.idr-backup = lib.mkIf monitored units;
      }
      else {idr.telemetry.sources.idr-backup = lib.mkIf monitored (declared // {inherit units;});}
    )
    (lib.mkIf monitored {
      systemd.services.idr-backup-metrics = {
        description = "Record the state of the backup jobs";
        serviceConfig = top.idr-lib.hardening.local {
          Type = "oneshot";
          TimeoutStartSec = "30s";
          ExecStart = "${report} ${lib.getExe' config.systemd.package "systemctl"} ${pkgs.writers.writeJSON "idr-backup-jobs.json" jobs} ${file}";
          RuntimeDirectory = "idr-backup-metrics";
          # The file stays between two runs, where root copies it from.
          RuntimeDirectoryPreserve = true;
        };
      };
      systemd.timers.idr-backup-metrics = {
        description = "Record the state of the backup jobs every minute";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnActiveSec = "1s";
          OnUnitActiveSec = "60s";
          AccuracySec = "5s";
        };
      };
    })
  ]
