# The default alerts on a scheduled backup, from the gauges that
# scheduled-backup.nu writes: one group for `idr.telemetry.alerts`.
{
  lib,
  # The source of a standalone service.
  unit,
  # The application in the names of metrics, and in those of alerts.
  prefix,
  product,
  # The cluster that the members report, or null for a standalone service.
  cluster,
}: let
  label = "idr_${prefix}_cluster";
  # The sources of a cluster's members can have different names. They all raise
  # the same alert, which Alertmanager sends once.
  scope =
    if cluster == null
    then {
      suffix = "";
      selector = ''source=${builtins.toJSON unit},endpoint="files",${label}=""'';
      by = "machine, source";
      name = "${product} {{ $labels.source }} on {{ $labels.machine }}";
      rule = {};
    }
    else {
      suffix = "-${lib.replaceStrings [":"] ["-"] cluster}";
      selector = ''endpoint="files",${label}=${builtins.toJSON cluster}'';
      by = label;
      name = "The ${product} cluster {{ $labels.${label} }}";
      # The alerts have this label anyway. promtool takes rules of one name and
      # the same labels for duplicates, as those of a standalone service.
      rule.labels.${label} = cluster;
    };
  time = name: "idr_${prefix}_backup_${name}_timestamp_seconds{${scope.selector}}";
  newest = query: "max by (${scope.by}) (${query})";
  # The member that reported an outcome can be gone since. The alerts last a
  # little over a day, so that those of a daily schedule do not end just before
  # its next run. They end before the success that resolved them is forgotten.
  completed = newest "max_over_time(${time "completed"}[25h])";
  # Triggered or reported in the last 24h30m, as a long run can fail more than a
  # day after its trigger. The last value excludes an old failure that a member
  # dropped with its state.
  failed = newest ''
    max_over_time(${time "failed"}[24h30m]) > time() - 88200
    or last_over_time(${time "failed"}[24h30m]) > min_over_time(${time "failed"}[24h30m])
  '';
  # What has been due for 15 minutes. While the newest trigger is more recent,
  # that is what was due before it, so that the next run of a schedule does not
  # interrupt the alert. It ends after 24h15m, before the failure of a member
  # that the same schedule triggered slightly earlier.
  overdue = newest ''
    ${time "due"} and (time() - ${time "triggered"} >= 900) < 87300
    or
    ${time "due"} offset 15m
      and time() - ${time "triggered"} < 900
      and time() - ${time "triggered"} offset 15m < 90000
  '';
  journal = "See the journal of the service's backup unit on each node.";
in {
  "idr-${prefix}-backup${scope.suffix}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) (lib.mapAttrs (_: rule: scope.rule // rule) {
    "Idr${product}BackupFailed" = {
      expr = "${failed} > ${completed}";
      annotations.summary = "${scope.name} has no complete backup since its last one failed or was interrupted. ${journal}";
    };
    "Idr${product}BackupMissed" = {
      # Neither beside a backup that runs nor for one that failed.
      expr = ''
        ${overdue} > (${failed} > ${completed} or ${completed})
        unless ${newest (time "started")} > 0
      '';
      annotations.summary = "${scope.name} has missed a scheduled backup: no node has made it. The database may not answer, or no node could tell whether it holds the mesh lease. ${journal}";
    };
    "Idr${product}BackupSlow" = {
      expr = "time() - min by (${scope.by}) (${time "started"} > 0) > 3600";
      for = "1m";
      annotations.summary = "${scope.name} has had a backup running for {{ $value | humanizeDuration }}. The timer starts no other backup on that node meanwhile.";
    };
  });
}
