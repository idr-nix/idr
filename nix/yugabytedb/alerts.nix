# The default alert on applying the declared configuration.
{
  lib,
  unit,
}: {
  idr-yugabytedb-operations.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
    # The time stays the same while systemd restarts a unit that fails.
    IdrYugabyteDBConfigurationPending = {
      expr = ''time() - max by (machine, source) (idr_yugabytedb_configuration_pending_since_timestamp_seconds{source=${builtins.toJSON unit},endpoint="files"} > 0) > 900'';
      for = "1m";
      annotations.summary = "YugabyteDB {{ $labels.source }} on {{ $labels.machine }} has tried for {{ $value | humanizeDuration }} to apply the declared YSQL roles, databases or placement. See the journal of {{ $labels.source }}-reconcile.service.";
    };
  };
}
