# Tests of the alerts on GOST's metrics, as a module of its service. promtool
# runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample;
  unit = config.systemd.unitName;
  scenario = promql.scenario {
    source = unit;
    endpoint = "gost";
    # A label of the operator's, which the alerts do not have.
    environment = "test";
  };
  fires = alert:
    map (machine: {
      exp_labels = {
        source = unit;
        inherit machine;
      };
      exp_annotations = lib.mapAttrs (_: lib.replaceStrings ["{{ $labels.source }}" "{{ $labels.machine }}"] [unit machine]) config.idr.telemetry.alerts.idr-gost.rules.${alert}.annotations;
    });

  chain = {
    chain = "upstream";
    node = "proxy";
  };
  on = machine: chain // {inherit machine;};
  relabelled = promql.relabelled chain // {machine = "relabelled";};
  errors = sample "gost_chain_errors_total";
  dials = sample "gost_chain_node_connect_duration_seconds_count";
  seconds = sample "gost_chain_node_connect_duration_seconds_sum";

  # Counters that jump once, at 10m. The jump leaves the range of ten minutes by
  # 20m.
  burst = count: "0x9 ${toString count}x50";
  restartedOnce = before: after: "${toString before}x9 ${toString after}x50";

  # Counters that jump every nine minutes from 10m until 37m, so that the range
  # always has a jump until 45m. increase() extrapolates it by up to a ninth.
  jumps = start: count: let
    after = n: toString (start + n * count);
  in "${after 1}x8 ${after 2}x8 ${after 3}x8 ${after 4}x23";
  sustained = count: "0x9 ${jumps 0 count}";
  restarted = before: count: "${toString before}x9 ${jumps 0 count}";
  whileSustained = firing: {
    "18m" = [];
    "24m" = [];
    "25m" = firing;
    "45m" = firing;
    "47m" = [];
  };

  unreachable = let
    alert = "IdrGostProxyUnreachable";
  in
    scenario {
      inherit alert;
      input = [
        # No dial ever succeeded, and the first failure creates the series.
        (errors (on "never") "_x9 1 ${jumps 1 5}")
        (errors (on "stopped") (sustained 20))
        (dials (on "stopped") "50x60")
        (errors (on "restarted") (restarted 100 20))
        # 20 failures beside 170 successes in ten minutes, and beside 210.
        (errors relabelled (sustained 20))
        (dials relabelled "0+17x60")
        (errors (on "tolerated") (sustained 20))
        (dials (on "tolerated") "0+21x60")
        (errors (on "few") (sustained 4))
        (errors (on "burst") (burst 20))
        (errors (on "restarted-once") (restartedOnce 100 20))
        # The proxy refuses destinations.
        (dials (on "denied") "0+10x60")
        (sample "gost_service_handler_errors_total" {
          machine = "denied";
          service = "socks";
        } "0+10x60")
      ];
      at = whileSustained (fires alert ["never" "stopped" "restarted" "relabelled"]);
    };

  slow = let
    alert = "IdrGostProxySlow";
    dialed = labels: count: duration: [(dials labels count) (seconds labels duration)];
  in
    scenario {
      inherit alert;
      input = lib.concatLists [
        (dialed (on "slow") (sustained 5) (sustained 6))
        (dialed relabelled (sustained 5) (sustained 6))
        (dialed (on "restarted") (restarted 100 5) (restarted 300 6))
        # An average of exactly one second.
        (dialed (on "limit") (sustained 5) (sustained 5))
        (dialed (on "few") (sustained 4) (sustained 40))
        (dialed (on "healthy") (sustained 100) (sustained 50))
        (dialed (on "burst") (burst 5) (burst 6))
        (dialed (on "restarted-once") (restartedOnce 100 5) (restartedOnce 300 6))
      ];
      at = whileSustained (fires alert ["slow" "relabelled" "restarted"]);
    };

  fileDescriptors = let
    alert = "IdrGostFileDescriptorsHigh";
    used = machine: open: limit: [
      (sample "process_open_fds" {inherit machine;} open)
      (sample "process_max_fds" {inherit machine;} limit)
    ];
    firing = fires alert ["high"];
  in
    scenario {
      inherit alert;
      input = lib.concatLists [
        # From 10m until 40m.
        (used "high" "10x9 86x29 10x20" "100x60")
        (used "limit" "85x60" "100x60")
        (used "unknown" "86x60" "0x60")
      ];
      at = {
        "24m" = [];
        "25m" = firing;
        "39m" = firing;
        "40m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-gost.tests = [unreachable slow fileDescriptors];
}
