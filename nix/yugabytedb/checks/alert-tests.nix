# Tests of the alerts on backups and on applying the declared configuration,
# as a module of the YugabyteDB service. promtool runs them while a machine
# with a collector is built.
#
# The cluster is the service's mesh prefix.
{cluster}: {
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  unit = config.systemd.unitName;

  backups = cluster: {
    inherit lib unit cluster;
    prefix = "yugabytedb";
    product = "YugabyteDB";
  };
  groups = cluster: import ../../telemetry/scheduled-backup.nix (backups cluster);
  tests = cluster: import ../../telemetry/checks/scheduled-backup.nix (backups cluster);

  configurationPending = let
    alert = "IdrYugabyteDBConfigurationPending";
    inherit (config.idr.telemetry.alerts.idr-yugabytedb-operations.rules.${alert}) annotations;
  in
    promql.scenario {
      source = unit;
      endpoint = "files";
      # A label of the operator's, which the alerts do not have.
      environment = "test";
    } {
      inherit alert;
      input = let
        pending = machine: promql.sample "idr_yugabytedb_configuration_pending_since_timestamp_seconds" {inherit machine;};
      in [
        # From 5m until 40m.
        (pending "m1" "0x4 300x34 0x160")
        (pending "m2" "0x4 300x34 0x160")
        (pending "brief" "0x4 300x14 0x180")
        (pending "applied" "0x200")
      ];
      at = let
        waited = duration:
          map (machine: {
            exp_labels = {
              inherit machine;
              source = unit;
            };
            exp_annotations = lib.mapAttrs (_:
              lib.replaceStrings
              ["{{ $labels.source }}" "{{ $labels.machine }}" "{{ $value | humanizeDuration }}"]
              [unit machine duration])
            annotations;
          }) ["m1" "m2"];
      in {
        "21m" = [];
        "22m" = waited "17m 0s";
        "39m" = waited "34m 0s";
        "40m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts =
    {idr-yugabytedb-operations.tests = [configurationPending];}
    // lib.mapAttrs (_: _: {tests = tests cluster;}) (groups cluster)
    # The group of a standalone node, which the service itself is not.
    // lib.mapAttrs (_: group: group // {tests = tests null;}) (groups null);
}
