# The machine's alert groups, checked while the machine is built by the tool
# of their language, with their tests: a mistake fails the build of the
# machine that declares it, not only of the ruler's. One derivation per
# language depends on the groups alone, so machines that declare the same
# groups share it.
{plan}: {
  lib,
  pkgs,
  ...
}: let
  # They run where the machine is built.
  tools = pkgs.buildPackages;
  promtool = lib.getExe' tools.prometheus.cli "promtool";
  lokitool = lib.getExe' tools.grafana-loki "lokitool";
  # Functions that Mimir's ruler takes, and promtool only on request.
  promqlFeatures = "--enable-feature=promql-experimental-functions";

  place = path: value: "cp ${pkgs.writeText "idr-telemetry-alerts.json" (builtins.toJSON value)} ${lib.escapeShellArg path}\n";
  groupsOf = groups: {groups = map (alert: alert.group) (lib.attrValues groups);};
  # A test file per group, next to a file with the group alone.
  tests = sources:
    lib.concatLists (lib.mapAttrsToList (source: groups:
      lib.mapAttrsToList (name: alert: let
        directory = "tests/${source}/${name}";
      in {
        file = "${directory}/tests.json";
        script =
          "mkdir -p ${lib.escapeShellArg directory}\n"
          + place "${directory}/rules.json" {groups = [alert.group];}
          + place "${directory}/tests.json" {
            rule_files = ["rules.json"];
            inherit (alert) tests;
          };
      })
      (lib.filterAttrs (_: alert: alert.tests != []) groups))
    sources);
  verify = language: sources: let
    tested = tests sources;
  in
    pkgs.runCommand "idr-telemetry-alerts-${language}" {} (
      "mkdir rules\n"
      + lib.concatStrings (lib.mapAttrsToList (source: groups: place "rules/${source}.json" (groupsOf groups)) sources)
      + {
        promql =
          "${promtool} check rules ${promqlFeatures} rules/*\n"
          + lib.optionalString (tested != []) (lib.concatMapStrings (test: test.script) tested
            + "${promtool} test rules ${promqlFeatures} ${lib.escapeShellArgs (map (test: test.file) tested)}\n");
        logql = "${lokitool} rules check rules/*\n";
      }
      .${
        language
      }
      + "touch $out\n"
    );

  byLanguage = lib.genAttrs ["promql" "logql"] (language:
    lib.filterAttrs (_: groups: groups != {})
    (lib.mapAttrs (_: lib.filterAttrs (_: alert: alert.language == language)) plan.alerts));
in {
  config = lib.mkIf plan.collecting {
    system.checks = lib.mapAttrsToList verify (lib.filterAttrs (_: sources: sources != {}) byLanguage);
  };
}
