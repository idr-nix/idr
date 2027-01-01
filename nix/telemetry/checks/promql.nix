# Writes a service's alert tests for promtool, and checks that a machine runs
# them. Imported by path.
{lib}: let
  # Another source, and another endpoint for each one that the input has, as
  # its series can differ only in that.
  others = [
    (labels: labels // {source = "other";})
    (labels:
      labels
      // {
        endpoint = "other-${labels.endpoint}";
        machine = "${labels.machine}-other";
      })
  ];
in {
  inherit others;

  sample = metric: labels: values: {inherit metric labels values;};

  # An application's labels beside labels of the operator's with the same names.
  relabelled = labels:
    lib.mapAttrs (_: _: "ops") labels
    // lib.mapAttrs' (name: lib.nameValuePair "exported_${name}") labels;

  # `own` has the labels that samples get by default, and a label that is null
  # is absent. `at` has the alerts that fire at each time. The same series from
  # `elsewhere` must add none.
  scenario = own: {
    alert,
    input,
    at,
    interval ? "1m",
    elsewhere ? others,
  }: {
    inherit interval;
    input_series = lib.concatMap (place:
      map ({
        metric,
        labels,
        values,
      }: let
        present = lib.filterAttrs (_: value: value != null) (place (own // labels));
      in {
        series = "${metric}{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") present)}}";
        inherit values;
      })
      input) ([lib.id] ++ elsewhere);
    alert_rule_test =
      lib.mapAttrsToList (eval_time: exp_alerts: {
        inherit eval_time exp_alerts;
        alertname = alert;
      })
      at;
  };

  # Whether the service tests every rule of the groups, as promtool passes a
  # rule that no test names.
  tested = source: service: groups: let
    untested = lib.concatLists (lib.mapAttrsToList (name: {group, ...}: let
      tests = lib.concatMap (test: test.alert_rule_test) service.idr.telemetry.alerts.${name}.tests;
      expects = fires: alert: lib.any (test: test.alertname == alert && (test.exp_alerts != []) == fires) tests;
    in
      map (rule: "${name}.${rule.alert}") (lib.filter (rule: !(expects true rule.alert && expects false rule.alert)) group.rules))
    groups);
  in
    lib.assertMsg (untested == []) "These alerts of ${source} need a test that fires and one that does not: ${lib.concatStringsSep ", " untested}";

  # The derivation in which promtool runs the tests of the machine.
  verification = config:
    lib.findFirst (check: check.name == "idr-telemetry-alerts-promql")
    (throw "A machine that collects must check its alerts.")
    config.system.checks;
}
