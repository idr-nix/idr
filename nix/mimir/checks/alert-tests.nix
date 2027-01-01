# Tests of Mimir's alerts on itself, as a module of its service. promtool runs
# them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample;
  scenario = promql.scenario own;
  unit = config.systemd.unitName;
  own = {
    source = unit;
    endpoint = "mimir";
    machine = "m1";
  };
  # The alerts keep no labels but the machine, the source and those given here.
  fires = labels: summary: {
    exp_labels = {inherit (own) source machine;} // labels;
    exp_annotations = {inherit summary;};
  };
  server = labels: "Mimir ${unit} on ${labels.machine or own.machine}";

  relabelled = labels: {machine = "m2";} // promql.relabelled labels;

  # A counter that rises until 40m, also over a restart, fires. One failure
  # and a restart alone do not, nor do the series in `ignored`.
  persistent = {
    alert,
    metric,
    failing ? [{}],
    ignored ? [],
    at,
  }:
    scenario {
      inherit alert;
      input =
        map (labels: sample metric labels "0+1x20 0+1x19 19x60") (failing ++ ignored)
        ++ [
          (sample metric (lib.head failing // {machine = "m3";}) "0x10 1x90")
          (sample metric (lib.head failing // {machine = "m4";}) "7x20 0x80")
        ];
      at = {
        "10m" = [];
        "35m" = at;
        "60m" = [];
      };
    };

  samplesRejected = let
    discarded = sample "cortex_discarded_samples_total";
    limit = {reason = "per_user_series_limit";};
    late = {reason = "sample-out-of-order";};
    firing = labels: fires labels "${server labels} discarded 120 samples in 10 minutes (${labels.exported_reason or labels.reason}).";
  in
    scenario {
      alert = "IdrMimirSamplesRejected";
      input = [
        # The counter appears with the first discarded sample. Two tenants
        # reach the threshold only together.
        (discarded (limit // {user = "a";}) "_x10 6+6x30 186x30")
        (discarded (limit // {user = "b";}) "_x10 6+6x30 186x30")
        (discarded late "_x10 12+12x30 372x30")
        (discarded (relabelled limit) "_x10 12+12x30 372x30")
        # A burst, and a few samples all the time.
        (discarded {reason = "rate_limited";} "0x10 5000x60")
        (discarded {reason = "max_label_names_per_series";} "0+9x70")
      ];
      at = {
        "25m" = [];
        "38m" = map firing [limit late (relabelled limit)];
        "55m" = [];
      };
    };

  pushesRejected = component: failing: ignored:
    persistent {
      inherit failing ignored;
      alert = "IdrMimirPushesRejected";
      metric = "cortex_${component}_instance_rejected_requests_total";
      at = map (labels: fires labels "${server labels} keeps rejecting pushes, because it has reached a limit of the instance (${labels.exported_reason or labels.reason}).") failing;
    };

  distributorRejecting = let
    limit = {reason = "distributor_max_inflight_push_requests";};
  in
    pushesRejected "distributor" [limit (relabelled limit)] [];

  ingesterRejecting = let
    write = {reason = "ingester_max_inflight_push_requests";};
    read = {reason = "ingester_max_inflight_read_requests";};
  in
    # The operator's own reason can have the name of the other limit.
    pushesRejected "ingester"
    [write (relabelled write) (relabelled write // read)]
    [read (relabelled read) (relabelled read // write)];

  uploadsFailing = persistent {
    alert = "IdrMimirBlockUploadsFailing";
    metric = "cortex_ingester_shipper_upload_failures_total";
    at = [(fires {} "${server {}} keeps failing to upload blocks to its object store. They stay on its disk.")];
  };

  headCompactionsFailing = persistent {
    alert = "IdrMimirHeadCompactionsFailing";
    metric = "cortex_ingester_tsdb_compactions_failed_total";
    at = [(fires {} "${server {}} keeps failing to write recent samples from its memory to blocks. Its memory and write-ahead log grow.")];
  };

  # Two tenants' rule groups, which make one alert without their names.
  ruleGroups = map (user: {
    inherit user;
    rule_group = "/var/lib/rules/${user}/shop;availability";
  }) ["a" "b"];

  evaluationsFailing = persistent {
    alert = "IdrMimirRuleEvaluationsFailing";
    metric = "cortex_prometheus_rule_evaluation_failures_total";
    failing = ruleGroups;
    at = [(fires {} "The ruler of ${server {}} keeps failing to evaluate rules. Their alerts may not fire.")];
  };

  evaluationsMissed = persistent {
    alert = "IdrMimirRuleEvaluationsMissed";
    metric = "cortex_prometheus_rule_group_iterations_missed_total";
    failing = ruleGroups;
    at = [(fires {} "The ruler of ${server {}} keeps skipping evaluations, because rule groups take longer than their interval.")];
  };

  compactorFailing = let
    failed = labels: reason: sample "cortex_compactor_runs_failed_total" (labels {inherit reason;});
    on = machine: labels: labels // {inherit machine;};
    firing = labels: fires labels "The compactor of ${server labels} failed at least twice in the last 3 hours. Queries slow down and retention can fall behind.";
  in
    scenario {
      alert = "IdrMimirCompactorFailing";
      interval = "5m";
      input = [
        # Failures at 1h and 2h, on m3 with a restart in between.
        (failed lib.id "error" "0x11 1x11 2x60")
        (failed relabelled "error" "0x11 1x11 2x60")
        (failed (on "m3") "error" "0x11 1x5 0x5 1x60")
        # Runs that shutdowns interrupt.
        (failed lib.id "shutdown" "0+1x84")
        (failed relabelled "shutdown" "0+1x84")
      ];
      at = {
        "1h30m" = [];
        "2h30m" = map (machine: firing {inherit machine;}) ["m1" "m2" "m3"];
        "5h" = [];
      };
    };

  walWritesFailing = let
    failed = sample "cortex_ingester_tsdb_wal_writes_failed_total";
  in
    scenario {
      alert = "IdrMimirWalWritesFailing";
      input = [
        (failed {} "0x5 1x50")
        # A restart.
        (failed {machine = "m2";} "3x8 0x47")
      ];
      at = {
        "5m" = [];
        "10m" = [(fires {} "${server {}} failed to write to its write-ahead log in the last 15 minutes. Its disk may be full or failing.")];
        "30m" = [];
      };
    };

  walCorrupted = let
    # The counter, and the time of the start in seconds.
    process = machine: corruptions: started: [
      (sample "cortex_ingester_tsdb_wal_corruptions_total" {inherit machine;} corruptions)
      (sample "process_start_time_seconds" {inherit machine;} started)
    ];
    firing = machine: fires {inherit machine;} "${server {inherit machine;}} found corruption in its write-ahead log. Recent samples that it had not written to a block can be missing.";
  in
    scenario {
      alert = "IdrMimirWalCorrupted";
      input =
        # Starts at 10m and has found it by the first scrape, at 12m.
        process "m1" "_x12 1x190" "_x12 600x190"
        # Finds it after replaying for 90 minutes.
        ++ process "m2" "0x89 1x110" "0x200"
        # Restarts at 21m and finds none.
        ++ process "m3" "1x20 0x180" "0x20 1260x180"
        # Never finds any.
        ++ process "m4" "0x200" "0x200";
      at = {
        "10m" = [(firing "m3")];
        "30m" = [(firing "m1")];
        "75m" = [];
        "100m" = [(firing "m2")];
        "160m" = [];
      };
    };

  replicasUnhealthy = let
    members = labels: sample "cortex_ring_members" ({name = "ingester";} // labels);
    unhealthy = {state = "Unhealthy";};
    firing = machine: count: fires {inherit machine;} "${server {inherit machine;}} has seen ${toString count} unhealthy members in a ring of its cluster for 15 minutes. A replica is down, or left without removing itself from the ring.";
  in
    scenario {
      alert = "IdrMimirReplicasUnhealthy";
      input = [
        (members unhealthy "0x5 1x30 0x30")
        (members (unhealthy // {name = "compactor";}) "0x5 2x30 0x30")
        (members (relabelled unhealthy) "0x5 1x30 0x30")
        # A short absence, and members in other states.
        (members (unhealthy // {machine = "m3";}) "0x5 1x10 0x50")
        (members {state = "ACTIVE";} "3x66")
        (members {state = "LEAVING";} "1x66")
        (members (relabelled {state = "ACTIVE";}) "3x66")
      ];
      at = {
        "15m" = [];
        "30m" = [(firing "m1" 2) (firing "m2" 1)];
        "45m" = [];
      };
    };

  rangeQuery = {route = "prometheus_api_v1_query_range";};
  # With prometheus_http_prefix = "/tsdb/metrics".
  prefixed = {route = "tsdb_metrics_api_v1_query";};
  pushes = map (route: {inherit route;}) ["api_v1_push" "api_v1_push_influx_write" "otlp_v1_metrics"];
  # A probe and requests between Mimir's components.
  otherRoutes = map (route: {inherit route;}) ["ready" "/cortex.Ingester/Push" "/cortex.Ingester/QueryStream"];

  requestsFailing = let
    requests = labels: status_code: sample "cortex_request_duration_seconds_count" (labels // {inherit status_code;});
    relabelledRequests = status_code: sample "cortex_request_duration_seconds_count" (relabelled (rangeQuery // {inherit status_code;}));
    failures = "0+1x30 30x30";
    successes = "0+9x60";
    firing = labels: fires labels "${server labels} answers 10% of the requests to ${labels.exported_route or labels.route} with a server error, not counting client errors.";
  in
    scenario {
      alert = "IdrMimirRequestsFailing";
      input =
        [
          (requests rangeQuery "500" failures)
          (requests rangeQuery "200" successes)
          # Client errors, which do not hide the failures.
          (requests rangeQuery "422" "0+1000x60")
          (requests prefixed "503" failures)
          (requests prefixed "200" successes)
          (relabelledRequests "500" failures)
          (relabelledRequests "200" successes)
          # Client errors alone, a few failures and a small share of failures.
          (requests {route = "prometheus_api_v1_query";} "400" "0+10x60")
          (requests {route = "prometheus_api_v1_labels";} "500" "0x5 4x54")
          (requests {route = "prometheus_api_v1_series";} "500" "0+1x60")
          (requests {route = "prometheus_api_v1_series";} "200" "0+30x60")
        ]
        ++ lib.concatMap (labels: [
          (requests labels "500" failures)
          (requests labels "200" successes)
        ])
        pushes
        ++ map (labels: requests labels "500" "0+10x60") otherRoutes;
      at = {
        "15m" = [];
        "25m" = map firing ([rangeQuery prefixed (relabelled rangeQuery)] ++ pushes);
        "45m" = [];
      };
    };

  queriesSlow = let
    bucket = labels: le: sample "cortex_request_duration_seconds_bucket" (labels // {inherit le;});
    count = sample "cortex_request_duration_seconds_count";
    # Half of them take longer than ten seconds.
    slow = labels: le: [
      (bucket labels le "0+1x40 40x30")
      (count labels "0+2x40 80x30")
    ];
    firing = labels: fires labels "${server labels} takes more than 10 seconds for 50% of the requests to ${labels.exported_route or labels.route}.";
  in
    scenario {
      alert = "IdrMimirQueriesSlow";
      input =
        slow rangeQuery "10.0"
        ++ [(bucket rangeQuery "25.0" "0+2x40 80x30")]
        ++ slow prefixed "10.0"
        ++ slow (relabelled rangeQuery) "10"
        ++ lib.concatMap (labels: slow labels "10.0") (pushes ++ otherRoutes)
        ++ [
          # Few queries, and a small share of slow ones.
          (bucket {route = "prometheus_api_v1_labels";} "10.0" "0x70")
          (count {route = "prometheus_api_v1_labels";} "0+1x70")
          (bucket {route = "prometheus_api_v1_query";} "10.0" "0+9x70")
          (count {route = "prometheus_api_v1_query";} "0+10x70")
        ];
      at = {
        "20m" = [];
        "35m" = map firing [rangeQuery prefixed (relabelled rangeQuery)];
        "60m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-mimir.tests = [
    samplesRejected
    distributorRejecting
    ingesterRejecting
    uploadsFailing
    headCompactionsFailing
    compactorFailing
    walWritesFailing
    walCorrupted
    replicasUnhealthy
    requestsFailing
    queriesSlow
    evaluationsFailing
    evaluationsMissed
  ];
}
