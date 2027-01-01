# Tests of the alerts of a Loki service, as a module of it. promtool runs them
# while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  inherit (config.idr) telemetry;
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample;
  scenario = promql.scenario own;
  unit = config.systemd.unitName;
  identity = {
    source = unit;
    machine = "m1";
  };
  # With the labels that the module itself gives its metrics, but for the limit
  # of the write-ahead log's disk, which has a test without it too.
  own = removeAttrs telemetry.labels ["idr_loki_wal_limit"] // identity // {endpoint = "loki";};
  started = machine: sample "process_start_time_seconds" {inherit machine;};
  # The labels are all that the alert has: what the rule must leave out, such
  # as a tenant or a URL, fails the test.
  firing = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations.summary = summary "Loki ${unit} on ${(identity // labels).machine}";
  };

  # As Loki names the route below a server.http_path_prefix of /logs.
  push = "logs_loki_api_v1_push";
  query = "loki_api_v1_query_range";
  relabelled = route: {machine = "m2";} // promql.relabelled {inherit route;};

  requestsFailing = let
    requests = labels: status_code: sample "loki_request_duration_seconds_count" (labels // {inherit status_code;});
    relabelledRequests = status_code: sample "loki_request_duration_seconds_count" (relabelled push // promql.relabelled {inherit status_code;});
    failures = "0+1x30 30x30";
    successes = "0+9x60";
    fires = labels: route: firing labels (server: "${server} answers 10% of the requests to ${route} with a server error, not counting client errors.");
  in
    scenario {
      alert = "IdrLokiRequestsFailing";
      input = [
        (requests {route = push;} "500" failures)
        (requests {route = push;} "204" successes)
        (relabelledRequests "500" failures)
        (relabelledRequests "204" successes)
        # Client errors do not hide failures.
        (requests {route = query;} "500" failures)
        (requests {route = query;} "200" successes)
        (requests {route = query;} "400" "0+1000x60")
        # Probes, tails, a few failures and a small share of failures.
        (requests {route = "ready";} "503" "0+10x60")
        (requests {route = "loki_api_v1_tail";} "500" "0+10x60")
        (requests {route = "loki_api_v1_labels";} "500" "0x5 4x54")
        (requests {route = "loki_api_v1_series";} "500" "0+1x60")
        (requests {route = "loki_api_v1_series";} "200" "0+30x60")
      ];
      at = {
        "15m" = [];
        "25m" = [
          (fires {route = push;} push)
          (fires {route = query;} query)
          (fires (relabelled push) push)
        ];
        "45m" = [];
      };
    };

  # Pushes and queries are equally slow, and each alert takes only its own.
  requestsSlow = alert: route: requests: let
    # Requests within five seconds, and all.
    durations = labels: le: fast: all: [
      (sample "loki_request_duration_seconds_bucket" (labels // {inherit le;}) fast)
      (sample "loki_request_duration_seconds_count" labels all)
    ];
    slow = labels: le: durations labels le "0+1x30 30x30" "0+4x30 120x30";
    fires = labels: firing labels (server: "${server} takes more than 5 seconds for 75% of the ${requests} to ${route}.");
  in
    scenario {
      inherit alert;
      input =
        lib.concatMap (route: slow {inherit route;} "5.0" ++ slow (relabelled route) "5") [push query]
        ++ lib.concatMap (route: slow {inherit route;} "5.0") ["ready" "loki_api_v1_tail"]
        # Few requests, fast pushes, and queries of which 40% are slow.
        ++ durations {route = "otlp_v1_logs";} "5.0" "0x60" "0+1x60"
        ++ durations {route = "loki_api_v1_labels";} "5.0" "0x60" "0+1x60"
        ++ durations {route = "api_prom_push";} "5.0" "0+2x60" "0+2x60"
        ++ durations {route = "loki_api_v1_query";} "5.0" "0+3x60" "0+5x60";
      at = {
        "15m" = [];
        "25m" = [(fires {inherit route;}) (fires (relabelled route))];
        "50m" = [];
      };
    };

  entriesRejected = let
    rejected = tenant: labels: sample "loki_discarded_samples_total" (labels // {inherit tenant;});
    limited = {reason = "rate_limited";};
    operator = {machine = "m2";} // promql.relabelled limited;
    fires = labels: firing labels (server: "${server} rejected 120 log entries in 10 minutes (rate_limited). A collector can send some of them again, and the others are lost.");
  in
    scenario {
      alert = "IdrLokiEntriesRejected";
      input = [
        # Enough only together.
        (rejected "a" limited "0+6x30 180x30")
        (rejected "b" limited "0+6x30 180x30")
        (rejected "a" operator "0+12x30 360x30")
        (rejected "a" {reason = "line_too_long";} "0+9x60")
      ];
      at = {
        "20m" = [];
        "28m" = [(fires limited) (fires operator)];
        "45m" = [];
      };
    };

  # Failures that go on for 40 minutes, a single one on m2, and one every 11
  # minutes on m3, as when the object store hangs.
  keepsFailing = alert: metric: labels: summary:
    scenario {
      inherit alert;
      input = [
        (sample metric labels "0+1x40 40x40")
        (sample metric (labels // {machine = "m2";}) "0x5 1x75")
        (sample metric (labels // {machine = "m3";}) "0x10 1x10 2x10 3x10 4x31")
      ];
      at = {
        "15m" = [];
        "35m" = [(firing {} summary) (firing {machine = "m3";} summary)];
        "75m" = [];
      };
    };
  ruleGroup = {rule_group = "/etc/system-services/logs/rules/anonymous/shop;errors";};

  walLimit = telemetry.labels.idr_loki_wal_limit or null;
  walDiskFull = {
    labels ? {},
    percentage,
    # Usage of the disk above the limit and below it.
    full,
    below,
  }: let
    instance = machine: start: failures: usage: [
      (started machine start)
      (sample "loki_ingester_wal_disk_full_failures_total" (labels // {inherit machine;}) failures)
      (sample "loki_ingester_wal_disk_usage_percent" (labels // {inherit machine;}) usage)
    ];
    fires = machine: firing (labels // {inherit machine;}) (server: "The disk with the write-ahead log of ${server} reached ${percentage} usage, where Loki refuses new logs, or ran out of space in the last 15 minutes.");
  in
    scenario {
      alert = "IdrLokiWalDiskFull";
      input =
        # One failure, below the limit.
        instance "m1" "-7200x70" "0x5 1x64" "${below}x70"
        # Above the limit from 20m to 40m, without another failure.
        ++ instance "m2" "-7200x70" "0x70" "${below}x19 ${full}x19 ${below}x30"
        # A failure before the first scrape of a new process.
        ++ instance "m3" "_x30 1800x40" "_x30 1x40" "_x30 ${below}x40";
      # An instance with another limit has a rule of its own.
      elsewhere =
        promql.others
        ++ [
          (labels:
            labels
            // {
              idr_loki_wal_limit = "0.5";
              machine = "${labels.machine}-limited";
            })
        ];
      at = {
        "5m" = [];
        "10m" = [(fires "m1")];
        "25m" = [(fires "m2")];
        "35m" = [(fires "m2") (fires "m3")];
        "50m" = [];
      };
    };

  walCorrupted = let
    corrupted = labels: sample "loki_ingester_wal_corruptions_total" (labels // {type = "other";});
    instance = machine: start: corruptions: [
      (started machine start)
      (corrupted {inherit machine;} corruptions)
    ];
    fires = machine: firing {inherit machine;} (server: "${server} found corruption in its write-ahead log when it started. Recent logs that it had not flushed can be missing.");
  in
    scenario {
      alert = "IdrLokiWalCorrupted";
      input =
        # Finds as much again when it restarts at 90m.
        instance "m1" "0x89 5400x80" "1x170"
        # Finds it after replaying for 80 minutes, when the counter appears.
        ++ instance "m2" "0x170" "_x80 1x90"
        # Starts without corruption.
        ++ instance "m3" "0x89 5400x80" "0x170"
        # Restarts at 10m, and finds as much again after 70 minutes.
        ++ instance "m4" "0x9 600x160" "1x9 stale _x69 1x90"
        # Corruption from before monitoring began.
        ++ instance "m5" "_x100 -7200x70" "_x100 1x70"
        # The operator changes a label, and the old series gets no stale marker.
        ++ [
          (started "m6" "-7200x170")
          (corrupted {
            machine = "m6";
            team = "a";
          } "1x99")
          (corrupted {
            machine = "m6";
            team = "b";
          } "_x100 1x70")
        ];
      at = {
        "30m" = [(fires "m1")];
        "70m" = [];
        "100m" = [(fires "m1") (fires "m2") (fires "m4")];
        "145m" = [(fires "m1")];
        "155m" = [];
        "165m" = [];
      };
    };

  notificationsDropped = let
    dropped = labels:
      sample "loki_prometheus_notifications_dropped_total" ({
          user = "anonymous";
          alertmanager = "https://loki:synthetic-password@alerts.example.test/api/v2/alerts";
        }
        // labels);
    fires = machine: firing {inherit machine;} (server: "The ruler of ${server} dropped alert notifications to an Alertmanager in the last 15 minutes.");
  in
    scenario {
      alert = "IdrLokiNotificationsDropped";
      input = [
        # The counter appears with its first drops, beside an older one of
        # another Alertmanager.
        (started "m1" "-7200x90")
        (dropped {} "_x30 3x60")
        (dropped {alertmanager = "https://other.example.test/api/v2/alerts";} "9x90")
        # It grows.
        (started "m2" "-7200x90")
        (dropped {machine = "m2";} "0x49 1x40")
        # Drops from before monitoring began.
        (started "m3" "_x20 -7200x70")
        (dropped {machine = "m3";} "_x20 5x70")
        # Drops before the first scrape of a new process.
        (started "m4" "_x70 4200x20")
        (dropped {machine = "m4";} "_x70 2x20")
        # The operator changes a label, and the old series gets no stale marker.
        (started "m5" "-7200x90")
        (dropped {
          machine = "m5";
          team = "a";
        } "4x39")
        (dropped {
          machine = "m5";
          team = "b";
        } "_x40 4x50")
      ];
      at = {
        "25m" = [];
        "35m" = [(fires "m1")];
        "42m" = [(fires "m1")];
        "47m" = [];
        "55m" = [(fires "m2")];
        "68m" = [];
        "75m" = [(fires "m4")];
        "88m" = [];
      };
    };

  compactor = telemetry.labels.idr_loki_compactor;
  single = compactor == "single";
  compactionStalled = let
    lastRun = sample "loki_boltdb_shipper_compact_tables_operation_last_successful_run_timestamp_seconds";
    text = name: "${name} has not compacted its index for at least 90 minutes, which it does every 10 minutes.";
    # Each instance alone has its alert, and replicas have one together.
    fires = machines:
      if single
      then map (machine: firing {inherit machine;} text) machines
      else [
        {
          exp_labels.idr_loki_compactor = compactor;
          exp_annotations.summary = text "The Loki cluster ${unit} with mesh ID ${compactor}";
        }
      ];
    alone = machines: lib.optionals single (fires machines);
  in
    scenario {
      alert = "IdrLokiCompactionStalled";
      interval = "5m";
      input = [
        # Compacts until 2h and again from 7h.
        (lastRun {} "0+300x24 7200x58 25200+300x10")
        # Succeeds for the first time at 2h50m, as the new leader among
        # replicas, and for the last time at 4h30m.
        (lastRun ({machine = "m2";} // lib.optionalAttrs (!single) {source = "${unit}-standby";}) "0x33 10200+300x20 16200x39")
      ];
      # Another cluster of the same source name, and an instance whose
      # schedule the rule does not know.
      elsewhere = [
        (labels:
          labels
          // {
            idr_loki_compactor = "other";
            machine = "${labels.machine}-other";
          })
        (labels: removeAttrs labels ["idr_loki_compactor"] // {machine = "${labels.machine}-unknown";})
      ];
      at = {
        "1h50m" = [];
        "2h30m" = alone ["m2"];
        "3h30m" = [];
        "5h" = alone ["m1"];
        "6h40m" = fires ["m1" "m2"];
        "7h10m" = alone ["m2"];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts =
    {
      idr-loki.tests = [
        requestsFailing
        (requestsSlow "IdrLokiPushesSlow" push "pushes")
        (requestsSlow "IdrLokiQueriesSlow" query "requests")
        entriesRejected
        (keepsFailing "IdrLokiFlushesFailing" "loki_ingester_chunks_flush_failures_total" {} (server: "${server} keeps failing to write chunks to its object store. They stay in its memory and write-ahead log."))
        (walDiskFull {
          percentage = "90%";
          full = "0.95";
          below = "0.85";
        })
        walCorrupted
        (keepsFailing "IdrLokiRuleEvaluationsFailing" "loki_prometheus_rule_evaluation_failures_total" ruleGroup (server: "The ruler of ${server} keeps failing to evaluate rules. Their alerts may not fire."))
        (keepsFailing "IdrLokiRuleEvaluationsMissed" "loki_prometheus_rule_group_iterations_missed_total" ruleGroup (server: "The ruler of ${server} keeps skipping evaluations, because rule groups take longer than their interval."))
        notificationsDropped
      ];
      "idr-loki-compaction${lib.optionalString (!single) "-${compactor}"}".tests = [compactionStalled];
    }
    // lib.optionalAttrs (walLimit != null) {
      # For a limit of 0.8, with a usage that the default permits.
      "idr-loki-wal-${lib.replaceStrings ["."] ["_"] walLimit}".tests = [
        (walDiskFull {
          labels.idr_loki_wal_limit = walLimit;
          percentage = "80%";
          full = "0.85";
          below = "0.75";
        })
      ];
    };
}
