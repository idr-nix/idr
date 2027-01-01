# Tests of the alerts on pending restarts and backups, as a module of the
# PostgreSQL service. promtool runs them while a machine with a collector is
# built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  unit = config.systemd.unitName;
  identity = {
    source = unit;
    machine = "m1";
  };
  scenario = promql.scenario (identity
    // {
      endpoint = "files";
      # A label of the operator's, which the alerts do not have.
      environment = "test";
    });
  fires = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations = {inherit summary;};
  };
  on = machine: {inherit machine;};
  server = machine: "PostgreSQL ${unit} on ${machine}";

  hour = 3600;
  week = 7 * 86400;
  always = value: "${toString value}x600";

  # 1 on a mesh member with backups while it is the primary.
  primary = machine:
    sample "patroni_primary" (on machine
      // {
        endpoint = "patroni";
        idr_pgbackrest = "patroni";
      });
  # Every member's files are up, but only a standalone one is always a primary.
  filesUp = machine: idr_pgbackrest: sample "up" (on machine // {inherit idr_pgbackrest;}) (always 1);
  demotedAt10m = machine: primary machine "1x9 0x190";

  # A primary with the schedules that it reports, 0 for a disabled one.
  schedules = machine: {
    full ? 0,
    diff ? 0,
    incr ? 0,
    relabel ? lib.id,
    role ? primary machine (always 1),
  }:
    [role]
    ++ lib.mapAttrsToList (type: seconds: sample "idr_postgresql_backup_interval_seconds" (on machine // relabel {inherit type;}) (always seconds))
    {inherit full diff incr;};

  restartPending = scenario {
    alert = "IdrPostgresqlRestartPending";
    interval = "5m";
    input = let
      pending = machine:
        sample "patroni_pending_restart" (on machine
          // {
            endpoint = "patroni";
            scope = "666666666666";
            name = machine;
          });
    in [
      # Pending from 1h until 26h.
      (pending "m1" "0x11 1x300 0x20")
      # Restarted in between.
      (pending "m2" "0x11 1x200 0x1 1x120")
    ];
    at = let
      firing = [(fires {} "${server "m1"} has waited for a restart for a day. Some of its changed parameters apply only after the restart.")];
    in {
      "24h55m" = [];
      "25h" = firing;
      "26h" = firing;
      "26h10m" = [];
    };
  };

  failing = {
    alert,
    metric,
    minutes,
    summary,
  }:
    scenario {
      inherit alert;
      input = let
        reported = machine: sample metric (on machine);
        # Fails from 10m until 50m.
        affected = "0x9 1x39 0x20";
      in [
        (primary "m1" (always 1))
        (reported "m1" affected)
        (filesUp "standalone" "standalone")
        (reported "standalone" affected)
        (primary "brief" (always 1))
        (reported "brief" "0x9 1x4 0x55")
        # Its old report remains.
        (demotedAt10m "demoted")
        (reported "demoted" (always 1))
      ];
      at = let
        firing = map (machine: fires (on machine) "${server machine} ${summary}") ["m1" "standalone"];
      in {
        "${toString (minutes + 9)}m" = [];
        "${toString (minutes + 10)}m" = firing;
        "49m" = firing;
        "50m" = [];
      };
    };

  started = machine: sample "idr_postgresql_backup_started_seconds" (on machine);
  # A loop's status gauge and the time of its file, by default always fresh.
  report = file: metric: machine: {
    values ? always 0,
    written ? "0+60x600",
    relabel ? lib.id,
  }: [
    (sample metric (on machine) values)
    (sample "node_textfile_mtime_seconds" (on machine // relabel {file = "/run/idr-telemetry/files/${unit}/${file}.prom";}) written)
  ];
  archiveReport = report "postgresql" "idr_postgresql_archive_failing";
  backupReport = report "pgbackrest" "idr_postgresql_backup_failing";
  missing = machine: fires (on machine) "${server machine} has not reported the state of its WAL archiving or of its backups for over an hour. A loop may have stopped, or a backup has run for over a day. See the journals of ${unit}-apply and ${unit}-backup.";

  reportMissing = scenario {
    alert = "IdrPostgresqlBackupReportMissing";
    input = let
      # Too old from 15m, and written again from 90m.
      stopped = "0x89 5400+60x60";
    in
      lib.concatLists [
        [(primary "m1" (always 1)) (started "m1" (always 0))]
        (archiveReport "m1" {})
        (backupReport "m1" {written = stopped;})

        [(filesUp "standalone" "standalone")]
        (archiveReport "standalone" {written = stopped;})
        (backupReport "standalone" {})

        # The apply loop runs, but cannot read the WAL's status.
        [(primary "unread" (always 1))]
        (archiveReport "unread" {values = "0x14 stale _x74 0x60";})
        (backupReport "unread" {})

        [(primary "relabelled" (always 1))]
        (archiveReport "relabelled" {relabel = relabelled;})
        (backupReport "relabelled" {
          relabel = relabelled;
          written = stopped;
        })

        # Becomes the primary at 15m, and its backup loop first reports at 90m.
        [(primary "promoted" "0x14 1x150")]
        (archiveReport "promoted" {})
        (backupReport "promoted" {
          values = "_x90 0x60";
          written = "_x90 5400+60x60";
        })

        # A backup from 5m until 100m.
        [(primary "busy" (always 1)) (started "busy" "_x5 300x94 0x60")]
        (archiveReport "busy" {})
        (backupReport "busy" {written = "0+60x5 300x93 6000+60x60";})

        # Without reports: a former primary, and one without backups.
        [
          (demotedAt10m "demoted")
          (filesUp "demoted" "patroni")
          (sample "patroni_primary" (on "unprotected" // {endpoint = "patroni";}) (always 1))
        ]
      ];
    at = let
      firing = map missing ["m1" "standalone" "unread" "relabelled" "promoted"];
    in {
      "74m" = [];
      "75m" = firing;
      "89m" = firing;
      "90m" = [];
    };
  };

  # A backup that started at 5m counts as a report for a day.
  backupStuck = scenario {
    alert = "IdrPostgresqlBackupReportMissing";
    interval = "5m";
    input =
      [(primary "m1" (always 1)) (started "m1" (always 300))]
      ++ archiveReport "m1" {written = "0+300x600";}
      ++ backupReport "m1" {written = always 300;};
    at = {
      "25h" = [];
      "25h10m" = [(missing "m1")];
    };
  };

  ended = machine: repo: type: sample "idr_postgresql_backup_end_seconds" (on machine // {inherit repo type;});
  overdue = {
    machine ? "m1",
    type,
    labels ? {repo = "1";},
    age,
  }:
    fires (on machine // labels // {inherit type;})
    "The ${type} backup of ${server machine} to repository 1 is overdue. The latest backup that counts for its schedule ended ${age} ago.";

  # Hourly schedules are missed two hours after the backup of 1m.
  backupOverdue = scenario {
    alert = "IdrPostgresqlBackupOverdue";
    input = let
      # The next backup ends at 150m.
      late = "60x149 9000x50";
      current = "60+60x200";
    in
      schedules "m1" {full = hour;}
      ++ schedules "all" {
        full = hour;
        diff = hour;
        incr = hour;
        role = filesUp "all" "standalone";
      }
      ++ schedules "diff" {
        full = week;
        diff = hour;
        incr = hour;
      }
      ++ schedules "incr" {
        full = week;
        diff = week;
        incr = hour;
      }
      ++ schedules "relabelled" {
        full = hour;
        relabel = relabelled;
      }
      ++ schedules "substituted" {
        full = week;
        diff = hour;
        incr = hour;
      }
      ++ schedules "disabled" {}
      ++ schedules "empty" {full = hour;}
      ++ schedules "demoted" {
        full = hour;
        role = demotedAt10m "demoted";
      }
      ++ [
        (ended "m1" "1" "full" late)
        # The backup in progress does not count before it ends.
        (started "m1" "_x100 6000x49 0x50")
        # Neither another repository nor a weaker backup stands in.
        (ended "m1" "2" "full" current)
        (ended "m1" "1" "incr" current)
        (ended "all" "1" "full" late)
        (ended "diff" "1" "full" (always 1))
        (ended "diff" "1" "diff" late)
        (ended "diff" "1" "incr" current)
        (ended "incr" "1" "full" (always 1))
        (ended "incr" "1" "diff" (always 30))
        (ended "incr" "1" "incr" late)
        (sample "idr_postgresql_backup_end_seconds" (on "relabelled"
          // relabelled {
            repo = "1";
            type = "full";
          })
        late)
        # A stronger backup counts for the weaker schedules.
        (ended "substituted" "1" "full" current)
        (ended "substituted" "1" "diff" (always 60))
        (ended "substituted" "1" "incr" (always 60))
        (ended "disabled" "1" "full" (always 60))
        (ended "demoted" "1" "full" (always 60))
        # No age since the epoch.
        (ended "empty" "1" "full" (always 0))
      ];
    at = {
      "131m" = [];
      "132m" = map (alert: overdue (alert // {age = "2h 11m 0s";})) [
        {type = "full";}
        {
          machine = "all";
          type = "full";
        }
        {
          machine = "diff";
          type = "diff";
        }
        {
          machine = "incr";
          type = "incr";
        }
        {
          machine = "relabelled";
          type = "full";
          labels = relabelled {repo = "1";};
        }
      ];
      "150m" = [];
    };
  };

  # A schedule of 25 hours is missed after 49 hours, not 50.
  graceCapped = scenario {
    alert = "IdrPostgresqlBackupOverdue";
    interval = "5m";
    input =
      schedules "m1" {full = 25 * hour;}
      ++ [(ended "m1" "1" "full" (always 60))];
    at = {
      "49h10m" = [];
      "49h20m" = [
        (overdue {
          type = "full";
          age = "2d 1h 19m 0s";
        })
      ];
    };
  };
in {
  _class = "service";
  config.idr.telemetry.alerts = {
    idr-postgresql-patroni.tests = [restartPending];
    idr-postgresql-backup.tests = [
      (failing {
        alert = "IdrPostgresqlArchiveFailing";
        metric = "idr_postgresql_archive_failing";
        minutes = 10;
        summary = "fails to archive its WAL. Point-in-time recovery lacks the latest changes, and the WAL fills the disk. See the journal of ${unit}.";
      })
      (failing {
        alert = "IdrPostgresqlBackupFailing";
        metric = "idr_postgresql_backup_failing";
        minutes = 15;
        summary = "fails to back up to at least one repository. See the journal of ${unit}-backup.";
      })
      reportMissing
      backupStuck
      backupOverdue
      graceCapped
    ];
  };
}
