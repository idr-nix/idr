# The default alerts on Patroni's pending restarts and on the backups.
{
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either value;
  inherit (config.idr) mesh postgresql telemetry;
  unit = config.systemd.unitName;
  ownOf = endpoint: ''source=${builtins.toJSON unit},endpoint="${endpoint}"'';
  own = ownOf "files";
  server = "PostgreSQL {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "by (machine, source)";

  # The primaries with backups, whatever their loops report. Another machine's
  # source of this name can run in the other mode or without backups.
  primary = ''max ${byInstance} (patroni_primary{${ownOf "patroni"},idr_pgbackrest="patroni"} == 1 or up{${own},idr_pgbackrest="standalone"})'';
  onPrimary = "and on (machine, source) ${primary}";
  failing = metric: "max ${byInstance} (${metric}{${own}}) == 1 ${onPrimary}";
  fresh = name: either "file" (file: ''${file}=~"(.*/)?${name}[.]prom"'') (file: "time() - node_textfile_mtime_seconds{${own},${file}} < 900");

  # `counted` are the types that satisfy the schedule, as in `due` of
  # backup.nu. The grace is another interval, of at most a day.
  overdue = type: counted: let
    interval = "max ${byInstance} (${either "type" (label: ''${label}="${type}"'') (selected: "idr_postgresql_backup_interval_seconds{${own},${selected}}")})";
    latest = "max by (machine, source, repo, exported_repo) (${either "type" (label: ''${label}=~"${counted}"'') (selected: "idr_postgresql_backup_end_seconds{${own},${selected}}")})";
  in ''
    label_replace(
      time() - (${latest} > 0)
        > on (machine, source) group_left ()
      ((${interval} > 0) + clamp_max(${interval}, 86400)),
      "type", "${type}", "", ""
    ) ${onPrimary}
  '';
in {
  _class = "service";
  config.idr.telemetry.labels = lib.mkIf (telemetry.collecting && postgresql.pgbackrest.enable) {
    idr_pgbackrest =
      if mesh.enable
      then "patroni"
      else "standalone";
  };
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules read the schedules from the metrics.
  config.idr.telemetry.alerts = lib.mkIf telemetry.collecting (lib.mkMerge [
    (lib.mkIf mesh.enable {
      idr-postgresql-patroni.rules = defaults {
        IdrPostgresqlRestartPending = {
          expr = "max ${byInstance} (patroni_pending_restart{${ownOf "patroni"}}) == 1";
          for = "24h";
          annotations.summary = "${server} has waited for a restart for a day. Some of its changed parameters apply only after the restart.";
        };
      };
    })
    (lib.mkIf postgresql.pgbackrest.enable {
      idr-postgresql-backup.rules = defaults {
        IdrPostgresqlArchiveFailing = {
          expr = failing "idr_postgresql_archive_failing";
          for = "10m";
          annotations.summary = "${server} fails to archive its WAL. Point-in-time recovery lacks the latest changes, and the WAL fills the disk. See the journal of {{ $labels.source }}.";
        };
        IdrPostgresqlBackupFailing = {
          expr = failing "idr_postgresql_backup_failing";
          for = "15m";
          annotations.summary = "${server} fails to back up to at least one repository. See the journal of {{ $labels.source }}-backup.";
        };
        IdrPostgresqlBackupReportMissing = {
          expr = ''
            ${primary}
            unless on (machine, source) (
              idr_postgresql_archive_failing{${own}}
              and on (machine, source) (${fresh "postgresql"})
              and on (machine, source) (
                idr_postgresql_backup_failing{${own}}
                and on (machine, source) (
                  ${fresh "pgbackrest"}
                  or time() - (idr_postgresql_backup_started_seconds{${own}} > 0) < 86400
                )
              )
            )
          '';
          for = "1h";
          annotations.summary = "${server} has not reported the state of its WAL archiving or of its backups for over an hour. A loop may have stopped, or a backup has run for over a day. See the journals of {{ $labels.source }}-apply and {{ $labels.source }}-backup.";
        };
        IdrPostgresqlBackupOverdue = {
          # One alert per repository, for the first schedule that is missed.
          expr = lib.concatStringsSep "or on (machine, source, repo, exported_repo)\n" [
            (overdue "full" "full")
            (overdue "diff" "full|diff")
            (overdue "incr" "full|diff|incr")
          ];
          for = "10m";
          annotations.summary = "The {{ $labels.type }} backup of ${server} to repository ${value "repo"} is overdue. The latest backup that counts for its schedule ended {{ $value | humanizeDuration }} ago.";
        };
      };
    })
  ]);
}
