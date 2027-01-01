# The alert rules of the source idr-backup. Every machine declares `metrics`
# alike, whichever jobs it has, and `logs` if it runs Sanoid.
{lib}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either value;
  own = ''source="idr-backup",endpoint="files"'';
  running = "idr_backup_running{${own}}";
  # A run in progress has no result yet, so this takes the latest one seen. The
  # hour lasts until IdrBackupSlow covers the run. The metric of the running
  # state drops jobs that the machine no longer has.
  failing = matches: ''
    (${either "backup_job" (label: "${label}${matches}") (job: "last_over_time(idr_backup_last_run_success{${own},${job}}[1h]) == 0")})
    and ${running}
  '';
  written = either "file" (file: ''${file}=~"(.*/)?backup[.]prom"'') (file: "time() - node_textfile_mtime_seconds{${own},${file}} > 300");
  job = "Backup job ${value "backup_job"} on {{ $labels.machine }}";
  # Sanoid only warns of a failed zfs command, and still exits with 0.
  warned = pattern: range: ''sum by (machine, source) (count_over_time({source="idr-backup",job="journal"} |~ `${pattern}` | unit="sanoid.service" [${range}])) > 0'';
in {
  logs = {
    IdrBackupSnapshotFailed = {
      expr = warned "CRITICAL ERROR: ([^ ]*/)?zfs snapshot (-r )?.+ failed, [0-9]+" "15m";
      annotations.summary = "Sanoid on {{ $labels.machine }} failed to take a snapshot in the last 15 minutes. See the journal of sanoid.";
    };
    IdrBackupPruningFailing = {
      expr = warned "could not remove .+ : [0-9]+" "10m";
      # A snapshot that a transfer holds cannot be removed until it ends.
      for = "15m";
      annotations.summary = "Sanoid on {{ $labels.machine }} keeps failing to remove expired snapshots, which continue to take up space. See the journal of sanoid, and check the snapshots for holds.";
    };
  };
  metrics.IdrBackupReplicationFailing = {
    expr = failing ''!="sanoid"'';
    for = "15m";
    annotations.summary = "Replication of ${value "backup_job"} to {{ $labels.machine }} has failed without a later success for 15 minutes. See the journal of idr-backup-${value "backup_job"}.";
  };
  metrics.IdrBackupSanoidFailing = {
    expr = failing ''="sanoid"'';
    for = "15m";
    annotations.summary = "Sanoid on {{ $labels.machine }} has failed to take or prune snapshots, without a later success for 15 minutes. See the journal of sanoid.";
  };
  metrics.IdrBackupMissed = {
    expr = "idr_backup_schedule_missed{${own}} == 1";
    for = "15m";
    annotations.summary = "${job} does not run on schedule. Its timer is inactive or overdue, or did not start the job.";
  };
  metrics.IdrBackupSlow = {
    # A run that outlasts its interval is followed by the next one at once,
    # which hides its result: a job that fails so shows only by never resting.
    expr = ''
      ${running} == 1 and (
        idr_backup_run_seconds{${own}} > 3600
        or (min_over_time(${running}[1h]) == 1 and ${running} offset 1h == 1)
      )
    '';
    annotations.summary = "${job} has been running for an hour, in one run or in several without a pause. See its journal for a slow transfer or repeated failures.";
  };
  metrics.IdrBackupMetricsMissing = {
    expr = "${written} or (up{${own}} unless on (machine, source) ${running})";
    for = "5m";
    annotations.summary = "The state of the backup jobs on {{ $labels.machine }} is missing or out of date. See the journal of idr-backup-metrics.";
  };
}
