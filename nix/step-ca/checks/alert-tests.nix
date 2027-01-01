# Tests of the alerts on step-ca's operations, as a module of its service.
# promtool runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  unit = config.systemd.unitName;
  scenario = promql.scenario {
    source = unit;
    endpoint = "step-ca";
    # A label of the operator's, which the alerts do not have.
    environment = "test";
  };
  fires = alert: machine: provisioner: {
    exp_labels =
      {
        source = unit;
        inherit machine;
      }
      // provisioner;
    exp_annotations = lib.mapAttrs (_:
      lib.replaceStrings [
        "{{ $labels.machine }}"
        "{{ $labels.source }}"
        ''{{ or $labels.exported_provisioner $labels.provisioner "(unknown)" }}''
      ] [
        machine
        unit
        (provisioner.exported_provisioner or provisioner.provisioner or "(unknown)")
      ])
    config.idr.telemetry.alerts.idr-step-ca-operations.rules.${alert}.annotations;
  };

  # Counts every minute from 11m until 40m, so that the third failure is at 13m.
  steady = perMinute: "0x10 ${toString perMinute}+${toString perMinute}x29 ${toString (30 * perMinute)}x30";
  # Two in ten minutes.
  few = "0+0.2x70";
  burst = "0x10 20x60";
  whileSteady = firing: {
    # The burst is still in the range.
    "19m" = [];
    "27m" = [];
    "28m" = firing;
    "40m" = firing;
    "50m" = [];
  };

  acme = {provisioner = "acme";};
  people = {provisioner = "people";};

  kinds = {
    x509 = "X509";
    ssh = "Ssh";
  };
  verbs = {
    signed = "Signing";
    renewed = "Renewal";
    rekeyed = "Rekey";
  };
  operations = lib.cartesianProduct {
    kind = lib.attrNames kinds;
    operation = lib.attrNames verbs;
  };
  metricOf = {
    kind,
    operation,
  }: "step_ca_${kind}_${operation}_total";

  failing = tested @ {
    kind,
    operation,
  }: let
    alert = "IdrStepCa${kinds.${kind}}${verbs.${operation}}Failing";
    # A failure of SSH has no certificate to tell its type, and counts together
    # with the successes.
    outcome = success: type: {inherit success;} // lib.optionalAttrs (kind == "ssh") {inherit type;};
    count = metric: machine: labels: sample metric ({inherit machine;} // labels);
    failed = machine: provisioner: count (metricOf tested) machine (provisioner // outcome "false" "unknown");
    succeeded = machine: provisioner: count (metricOf tested) machine (provisioner // outcome "true" "host");
  in
    scenario {
      inherit alert;
      input =
        [
          # Another provisioner's successes do not hide the failures.
          (failed "only-failures" acme (steady 1))
          (succeeded "only-failures" people (steady 1000))
          (failed "unknown" {provisioner = "";} (steady 1))
          # Failures of 11%, and of 9%.
          (failed "mixed" acme (steady 1))
          (succeeded "mixed" acme (steady 8))
          (failed "tolerated" acme (steady 1))
          (succeeded "tolerated" acme (steady 10))
          (count (metricOf tested) "relabelled" (relabelled (acme // outcome "false" "unknown")) (steady 1))
          (count (metricOf tested) "relabelled" (relabelled (acme // outcome "true" "host")) (steady 8))
          # The operator's label says otherwise.
          (count (metricOf tested) "successful" (acme
            // outcome "false" "ops"
            // {exported_success = "true";}) (steady 5))
          # Enough failures only if the provisioners counted together.
          (failed "few" acme few)
          (failed "few" people few)
          (failed "burst" acme burst)
        ]
        ++ map (other: count (metricOf other) "other-operations" (acme // {success = "false";}) (steady 1))
        (lib.remove tested operations);
      at = whileSteady [
        (fires alert "only-failures" acme)
        (fires alert "unknown" {})
        (fires alert "mixed" acme)
        (fires alert "relabelled" (relabelled acme))
      ];
    };

  kms = let
    alert = "IdrStepCaKmsFailing";
    errors = machine: sample "step_ca_kms_errors" {inherit machine;};
    signed = machine: sample "step_ca_kms_signed" {inherit machine;};
  in
    scenario {
      inherit alert;
      input = [
        # Successes do not hide the errors.
        (errors "failing" (steady 1))
        (signed "failing" (steady 1000))
        (errors "few" few)
        (errors "burst" burst)
        (errors "healthy" "0x70")
        (signed "healthy" (steady 10))
      ];
      at = whileSteady [(fires alert "failing" {})];
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-step-ca-operations.tests = map failing operations ++ [kms];
}
