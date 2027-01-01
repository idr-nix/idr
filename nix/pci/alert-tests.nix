# Tests of the alerts on PCI assignments, which promtool runs while a machine
# with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../telemetry/checks/promql.nix {inherit lib;};
  inherit (import ../telemetry/promql.nix {inherit lib;}) value;
  inherit (promql) sample relabelled;
  identity = {
    source = "pci";
    endpoint = "files";
    # A label of the operator's.
    environment = "test";
  };
  scenario = promql.scenario identity;
  on = machine: {inherit machine;};

  missing = {
    device = "gpu";
    owner = "west";
    driver = "vfio-pci";
    reason = "missing";
  };
  # No unit claims it.
  unclaimed = {
    device = "spare";
    owner = "(unclaimed)";
    driver = "host";
    reason = "identity";
  };
  issue = sample "idr_pci_device_issue";
  success = sample "idr_pci_reconciliation_success";

  # `own` has the program's labels, and `labels` those that the series has.
  fires = alert: machine: own: labels: {
    exp_labels = identity // on machine // labels;
    exp_annotations = lib.mapAttrs (_:
      lib.replaceStrings [
        "{{ $labels.machine }}"
        (value "device")
        (value "owner")
        (value "driver")
        (value "reason")
      ] [
        machine
        (own.device or "")
        (own.owner or "")
        (own.driver or "")
        (own.reason or "")
      ])
    config.idr.telemetry.sources.pci.alerts.idr-pci.rules.${alert}.annotations;
  };

  # From 10m until 30m, and for four minutes.
  present = "_x10 1x19 stale";
  failing = "1x9 0x19 1x20";
  brief = "_x10 1x3 stale";

  unavailable = let
    alert = "IdrPciDeviceUnavailable";
  in
    scenario {
      inherit alert;
      input = [
        (issue (on "m1" // missing) present)
        (issue (on "m1" // unclaimed) present)
        (success (on "m1") failing)
        # An optional device of the same machine is absent.
        (sample "idr_pci_device_present" (on "m1"
          // {
            device = "optional";
            owner = "west";
            driver = "vfio-pci";
          }) "0x50")
        (issue (on "relabelled" // relabelled missing) present)
        (issue (on "relabelled" // relabelled unclaimed) present)
        (issue (on "brief" // missing) brief)
      ];
      at = let
        firing = [
          (fires alert "m1" missing missing)
          (fires alert "m1" unclaimed unclaimed)
          (fires alert "relabelled" missing (relabelled missing))
          (fires alert "relabelled" unclaimed (relabelled unclaimed))
        ];
      in {
        "14m" = [];
        "15m" = firing;
        "29m" = firing;
        "30m" = [];
      };
    };

  failed = let
    alert = "IdrPciReconciliationFailed";
  in
    scenario {
      inherit alert;
      input = [
        (success (on "failed") failing)
        # An issue from another endpoint explains nothing.
        (success (on "unrelated") failing)
        (issue (on "unrelated" // missing // {endpoint = "metrics";}) present)
        (success (on "explained") failing)
        (issue (on "explained" // missing) present)
        (success (on "relabelled") failing)
        (issue (on "relabelled" // relabelled missing) present)
        # A pass that stops early at 20m withdraws the issue of the one before.
        (success (on "superseded") failing)
        (issue (on "superseded" // missing) "_x10 1x9 stale")
        (success (on "brief") "1x9 0x3 1x40")
        # The machine no longer has assignments.
        (success (on "retired") "1x9 0x3 stale")
      ];
      at = let
        firing = map (machine: fires alert machine {} {});
      in {
        "14m" = [];
        "15m" = firing ["failed" "unrelated"];
        "24m" = firing ["failed" "unrelated"];
        "25m" = firing ["failed" "unrelated" "superseded"];
        "29m" = firing ["failed" "unrelated" "superseded"];
        "30m" = [];
      };
    };
in {
  # Without assignments the machine must have no source.
  idr.telemetry = lib.mkIf (config.idr.pci.devices != {}) {
    sources.pci.alerts.idr-pci.tests = [unavailable failed];
  };
}
