# Tests of the alerts on backup jobs, as a module of the backup service.
# promtool runs them while a backup server with a collector is built.
{lib, ...}: let
  promql = import ../../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  identity = {
    source = "idr-backup";
    endpoint = "files";
  };
  scenario = promql.scenario identity;
  fires = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations = {inherit summary;};
  };
  on = machine: {inherit machine;};
  replication = "source-aaaaaaaaaaaa";
  of = machine: backup_job: {inherit machine backup_job;};
  # A job beside an operator's label of the same name.
  relabelledOf = machine: backup_job: on machine // relabelled {inherit backup_job;};
  running = sample "idr_backup_running";
  always = value: "${toString value}x200";

  failing = {
    alert,
    job,
    # A job of the other kind, which has an alert of its own.
    other,
    summary,
  }:
    scenario {
      inherit alert;
      input = let
        reported = labels: success: runs: [
          (sample "idr_backup_last_run_success" labels success)
          (running labels runs)
        ];
        # Fails from 10m until 50m. The run from 20m until 30m has no result
        # while it is in progress.
        affected = labels: reported labels "1x9 0x9 stale _x9 0x19 1x60" "0x19 1x9 0x90";
      in
        lib.concatLists [
          (affected (of "m1" job))
          (affected (relabelledOf "relabelled" job))
          (reported (of "m1" other) (always 0) (always 0))
          (reported (relabelledOf "relabelled" other) (always 0) (always 0))
          # The next run succeeds.
          (reported (of "brief" job) "1x9 0x9 1x90" (always 0))
          # A job that the machine no longer has leaves its last failure.
          (reported (of "removed" job) "0x9 stale" "0x9 stale")
        ];
      at = let
        firing = [
          (fires (of "m1" job) (summary "m1"))
          (fires (relabelledOf "relabelled" job) (summary "relabelled"))
        ];
      in {
        "24m" = [];
        "25m" = firing;
        "49m" = firing;
        "50m" = [];
      };
    };

  missed = scenario {
    alert = "IdrBackupMissed";
    input = let
      reported = sample "idr_backup_schedule_missed";
      affected = "0x9 1x39 0x60";
    in [
      (reported (of "m1" replication) affected)
      (reported (of "m1" "sanoid") (always 0))
      (reported (relabelledOf "relabelled" "sanoid") affected)
      (reported (of "brief" replication) "0x9 1x9 0x90")
    ];
    at = let
      summary = job: machine: "Backup job ${job} on ${machine} does not run on schedule. Its timer is inactive or overdue, or did not start the job.";
      firing = [
        (fires (of "m1" replication) (summary replication "m1"))
        (fires (relabelledOf "relabelled" "sanoid") (summary "sanoid" "relabelled"))
      ];
    in {
      "24m" = [];
      "25m" = firing;
      "49m" = firing;
      "50m" = [];
    };
  };

  slow = scenario {
    alert = "IdrBackupSlow";
    input = let
      reported = machine: seconds: runs: [
        (sample "idr_backup_run_seconds" (of machine replication) seconds)
        (running (of machine replication) runs)
      ];
    in
      lib.concatLists [
        # One run from 10m until 80m, which stays the latest until 102m.
        (reported "m1" "0x9 0+60x70 4200x20 300x60" "0x9 1x69 0x90")
        # Reports only since 50m, during a run from 9m until 80m.
        (reported "resumed" "_x50 2460+60x29 4260x60" "_x50 1x29 0x60")
        # Short runs without a pause from 10m until 100m.
        (reported "restless" (always 240) "0x9 1x89 0x60")
        # The machine no longer has the job from 65m.
        (reported "removed" "240x64 stale" "0x4 1x59 stale")
        # Seen idle once, at 51m.
        (reported "paused" (always 240) "1x50 0 1x90")
        # Reports only since 50m.
        (reported "recent" "_x50 240x90" "_x50 1x90")
      ];
    at = let
      firing = map (machine: fires (of machine replication) "Backup job ${replication} on ${machine} has been running for an hour, in one run or in several without a pause. See its journal for a slow transfer or repeated failures.");
      all = firing ["m1" "resumed" "restless"];
    in {
      "69m" = [];
      "70m" = all;
      "79m" = all;
      "80m" = firing ["restless"];
      "99m" = firing ["restless"];
      "100m" = [];
    };
  };

  metricsMissing = scenario {
    alert = "IdrBackupMetricsMissing";
    input = let
      written = labels: sample "node_textfile_mtime_seconds" labels;
      up = machine: sample "up" (on machine) (always 1);
      # Last written at 10m, then again from 42m.
      stopped = "0+60x10 600x30 2520+60x60";
    in [
      (up "m1")
      (running (of "m1" replication) (always 0))
      (written (on "m1" // file) stopped)

      (up "relabelled")
      (running (relabelledOf "relabelled" replication) (always 0))
      (written (on "relabelled" // relabelled file) stopped)

      # The file is gone from 16m until 42m.
      (up "absent")
      (running (of "absent" "sanoid") "0x15 stale _x25 0x60")
      (written (on "absent" // file) "0+60x15 stale _x25 2520+60x60")
    ];
    at = let
      firing = map ({
        machine,
        labels ? {},
      }:
        fires (on machine // labels) "The state of the backup jobs on ${machine} is missing or out of date. See the journal of idr-backup-metrics.") [
        {
          machine = "m1";
          labels = file;
        }
        {
          machine = "relabelled";
          labels = relabelled file;
        }
        {machine = "absent";}
      ];
    in {
      "20m" = [];
      "21m" = firing;
      "41m" = firing;
      "42m" = [];
    };
  };
  file = {file = "/run/idr-telemetry/files/idr-backup/backup.prom";};
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-backup.tests = [
    (failing {
      alert = "IdrBackupReplicationFailing";
      job = replication;
      other = "sanoid";
      summary = machine: "Replication of ${replication} to ${machine} has failed without a later success for 15 minutes. See the journal of idr-backup-${replication}.";
    })
    (failing {
      alert = "IdrBackupSanoidFailing";
      job = "sanoid";
      other = replication;
      summary = machine: "Sanoid on ${machine} has failed to take or prune snapshots, without a later success for 15 minutes. See the journal of sanoid.";
    })
    missed
    slow
    metricsMissing
  ];
}
