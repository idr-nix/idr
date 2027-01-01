# Tests of Tempo's alerts on itself, for the groups that the service has, as a
# module of it. promtool runs them while a machine with a collector is built.
{groups}: {
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  scenario = promql.scenario (identity // {endpoint = "tempo";});
  unit = config.systemd.unitName;
  identity = {
    source = unit;
    machine = "m1";
  };
  started = labels: sample "process_start_time_seconds" {inherit (labels) machine endpoint;};
  # The labels are all that the alert has: a tenant among them fails the test.
  firing = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations.summary = summary "Tempo ${unit} on ${(identity // labels).machine}";
  };
  perTenant = metric: labels: values: map (tenant: sample metric (labels // {inherit tenant;}) values) ["a" "b"];

  # Single events of a counter, on each endpoint that the rule covers.
  sparse = {
    alert,
    metric,
    endpoints,
    reason,
    ignored,
    summary,
  }: let
    lost = {inherit reason;};
    fires = machine: labels: map (endpoint: firing (labels // {inherit machine endpoint;}) summary) endpoints;
    instance = machine: endpoint: start: labels: values:
      [(started {inherit machine endpoint;} start)]
      ++ perTenant metric (labels // {inherit machine endpoint;}) values;
  in
    scenario {
      inherit alert;
      input = lib.concatMap (endpoint:
        # The counter appears with its first event.
          instance "m1" endpoint "-7200x70" lost "_x20 3x50"
          # Events from before monitoring began.
          ++ instance "m2" endpoint "_x20 -7200x50" lost "_x20 5x50"
          # It grows once.
          ++ instance "m3" endpoint "-7200x70" (relabelled lost) "0x24 1x45"
          # An event before the first scrape of a new process.
          ++ instance "m4" endpoint "_x50 3000x20" lost "_x50 2x20"
          # Another reason, also where the operator's label has the matching one.
          ++ instance "m5" endpoint "-7200x70" {reason = ignored;} "0+10x70"
          ++ instance "m6" endpoint "-7200x70" {
            inherit reason;
            exported_reason = ignored;
          } "0+10x70")
      endpoints;
      at = {
        "15m" = [];
        "30m" = fires "m1" lost ++ fires "m3" (relabelled lost);
        "45m" = [];
        "55m" = fires "m4" lost;
        "68m" = [];
      };
    };

  spansLost = endpoints:
    sparse {
      alert = "IdrTempoSpansLost";
      metric = "tempo_discarded_spans_total";
      inherit endpoints;
      reason = "trace_too_large";
      ignored = "rate_limited";
      summary = server: "${server} dropped spans that it had already accepted in the last 15 minutes (trace_too_large). Their traces are incomplete.";
    };

  recordsDropped = sparse {
    alert = "IdrTempoRecordsDropped";
    metric = "tempo_live_store_records_dropped_total";
    endpoints = ["tempo" "live-store"];
    reason = "decoding_failed";
    ignored = "too_old";
    summary = server: "The live-store of ${server} dropped records from Kafka in the last 15 minutes (decoding_failed). Queries for recent traces can miss spans.";
  };

  spansRefused = let
    metric = "tempo_discarded_spans_total";
    limited = {
      endpoint = "distributor";
      reason = "rate_limited";
    };
    invalid =
      {
        endpoint = "tempo";
        machine = "m2";
      }
      // relabelled {reason = "invalid_trace_id";};
    fires = reason: labels: firing labels (server: "${server} refused 120 spans in 10 minutes (${reason}).");
  in
    scenario {
      alert = "IdrTempoSpansRefused";
      input =
        # Enough only together.
        perTenant metric limited "0+6x30 180x30"
        ++ [
          (sample metric invalid "0+12x30 360x30")
          # A burst, a few spans all the time, and spans lost later.
          (sample metric (limited // {machine = "m3";}) "0x10 5000x50")
          (sample metric (limited // {machine = "m4";}) "0+9x60")
          (sample metric {reason = "trace_too_large";} "0+100x60")
        ];
      at = {
        "20m" = [];
        "28m" = [(fires "rate_limited" limited) (fires "invalid_trace_id" invalid)];
        "45m" = [];
      };
    };

  # Backlogs until 35m, of a slow consumer and of stalled ones.
  behind = {
    alert,
    endpoint,
    # The names that the counter of completed work can have.
    completed,
    normal,
    late,
    summary,
  }: let
    partition = machine: {
      inherit endpoint machine;
      group = "tempo";
      partition = "0";
    };
    start = machine: started {inherit endpoint machine;};
    unread = machine: sample "tempo_ingest_group_partition_lag" (partition machine);
    age = machine: sample "tempo_ingest_group_partition_lag_seconds" (partition machine);
    done = metric: machine: perTenant metric {inherit endpoint machine;};
    # Work completed every 5 minutes.
    progress = first: lib.concatMapStringsSep " " (count: "${toString count}x4") (lib.range first 13);
    backlog = "0x5 10+10x29 0x30";
  in
    scenario {
      inherit alert;
      input =
        map (machine: start machine "-7200x65") ["m1" "m2" "m3" "m4" "m5" "m6"]
        # It works, but on old records.
        ++ [
          (unread "m1" backlog)
          (age "m1" "0x5 ${toString late}x29 0x30")
          # Normal consumption, whose backlog is never empty.
          (unread "m2" "20x65")
          (age "m2" "${toString normal}x65")
          # A short delay.
          (unread "m3" "20x65")
          (age "m3" "0x5 ${toString late}x9 0x50")
          # No records after old ones.
          (unread "m4" "0x65")
          (age "m4" "${toString late}x65")
          # Stalled after recent records, and before any.
          (unread "m5" backlog)
          (age "m5" "10x65")
          (unread "m6" backlog)
          # A stalled consumer hands over at 18m, and the next one completes its
          # first work 8 minutes later.
          (start "m7" "-7200x17 stale")
          (unread "m7" "0x5 10+10x11 stale")
          (start "m8" "_x18 1080x47")
          (unread "m8" "_x18 200x47")
        ]
        ++ lib.concatMap (machine: done (lib.head completed) machine (progress 0)) ["m1" "m2" "m3"]
        ++ lib.concatMap (machine: done (lib.head completed) machine "7x65") ["m4" "m5"]
        ++ done (lib.last completed) "m8" "_x26 ${progress 1}";
      at = {
        "15m" = [];
        "30m" = map (machine: firing {inherit machine;} summary) ["m1" "m5" "m6"];
        "45m" = [];
      };
    };

  # Failures that go on for 40 minutes, a single one and a restart.
  keepsFailing = endpoint: alert: metric: summary:
    scenario {
      inherit alert;
      input =
        perTenant metric {inherit endpoint;} "0+1x40 40x40"
        ++ [
          (sample metric {
            inherit endpoint;
            machine = "m2";
          } "0x5 1x75")
          (sample metric {
            inherit endpoint;
            machine = "m3";
          } "7x20 0x60")
        ];
      at = {
        "15m" = [];
        "30m" = [(firing {} summary)];
        "75m" = [];
      };
    };

  search = {route = "api_search";};
  # Below an http_api_prefix.
  prefixed = {route = "tempo_api_v2_traces_traceid";};
  # Requests from the frontend to the queriers, a probe, other API routes and
  # a stream.
  otherRoutes = ["querier_api_search" "tempo_querier_api_traces_traceid" "ready" "api_echo" "/tempopb.StreamingQuerier/Search"];
  otherRouteLabels =
    map (route: {inherit route;}) otherRoutes
    ++ [
      {
        route = "api_search";
        exported_route = "ready";
      }
    ];
  answered = [search prefixed ({machine = "m2";} // relabelled search)];
  firingRoute = labels: summary:
    firing (labels // {endpoint = "tempo";}) (server: summary server (labels.exported_route or labels.route));

  queriesFailing = let
    requests = labels: status_code: sample "tempo_request_duration_seconds_count" (labels // {inherit status_code;});
    failing = request: [
      (request "500" "0+1x30 30x30")
      (request "200" "0+9x60")
      # Client errors do not hide failures.
      (request "400" "0+1000x60")
    ];
    relabelledRequest = status_code:
      sample "tempo_request_duration_seconds_count" ({machine = "m2";} // relabelled (search // {inherit status_code;}));
  in
    scenario {
      alert = "IdrTempoQueriesFailing";
      input =
        failing (requests search)
        ++ failing (requests prefixed)
        ++ failing relabelledRequest
        ++ map (labels: requests labels "500" "0+10x60") otherRouteLabels
        # A few failures and a small share of failures.
        ++ [
          (requests {route = "api_metrics_query_range";} "500" "0x5 4x54")
          (requests {route = "api_search_tags";} "500" "0+1x60")
          (requests {route = "api_search_tags";} "200" "0+30x60")
        ];
      at = {
        "15m" = [];
        "25m" = map (labels: firingRoute labels (server: route: "${server} answers 10% of the requests to ${route} with a server error, not counting client errors.")) answered;
        "45m" = [];
      };
    };

  queriesSlow = let
    # Requests within ten seconds, and all.
    durations = le: fast: all: labels: [
      (sample "tempo_request_duration_seconds_bucket" (labels // {inherit le;}) fast)
      (sample "tempo_request_duration_seconds_bucket" (labels // {le = "+Inf";}) all)
      (sample "tempo_request_duration_seconds_count" labels all)
    ];
    slow = le: durations le "0+1x30 30x30" "0+4x30 120x30";
  in
    scenario {
      alert = "IdrTempoQueriesSlow";
      input =
        slow "10.0" search
        ++ lib.concatMap (slow "10") (lib.tail answered)
        ++ lib.concatMap (slow "10.0") otherRouteLabels
        # Few requests, and requests of which 40% are slow.
        ++ durations "10.0" "0x60" "0+1x60" {route = "api_metrics_query_range";}
        ++ durations "10.0" "0+3x60" "0+5x60" {route = "api_search_tags";};
      at = {
        "15m" = [];
        "25m" = map (labels: firingRoute labels (server: route: "${server} takes more than 10 seconds for 75% of the requests to ${route}.")) answered;
        "50m" = [];
      };
    };

  compaction = {job_type = "compaction";};
  relabelledCompaction = {machine = "m6";} // relabelled compaction;
  firingJobs = labels: firing (labels // {endpoint = "tempo";});

  jobsFailing = let
    metric = "tempo_backend_scheduler_jobs_failed_total";
    # Once an hour, until 4h.
    hourly = "0x11 1x11 2x11 3x11 4x40";
  in
    scenario {
      alert = "IdrTempoBackendJobsFailing";
      interval = "5m";
      input =
        perTenant metric compaction hourly
        ++ [
          (sample metric relabelledCompaction hourly)
          # A single failure.
          (sample metric (compaction // {machine = "m2";}) "0x11 1x76")
        ];
      at = {
        "2h30m" = [];
        "3h30m" = map (labels: firingJobs labels (server: "Backend jobs of ${server} have kept failing for 2 hours (compaction). Queries can slow down, and expired traces can stay in the storage.")) [compaction relabelledCompaction];
        "6h" = [];
      };
    };

  jobsStalled = let
    on = machine: labels: labels // {inherit machine;};
    start = machine:
      started {
        inherit machine;
        endpoint = "tempo";
      };
    pending = sample "tempo_backend_scheduler_jobs_pending";
    completed = sample "tempo_backend_scheduler_jobs_completed_total";
    # A job every 50 minutes.
    progress = first: last: lib.concatMapStringsSep " " (count: "${toString count}x9") (lib.range first last);
    fires = labels: firingJobs labels (server: "${server} has had backend jobs waiting for an hour and completed none (compaction). Its backend workers may be stuck or unable to reach the scheduler.");
    previousLeader = on "m2" compaction;
  in
    scenario {
      alert = "IdrTempoBackendJobsStalled";
      interval = "5m";
      input =
        # No compaction from 1h to 4h, which jobs of another type do not hide.
        perTenant "tempo_backend_scheduler_jobs_pending" compaction "0x11 3x35 0x12"
        ++ [
          (start "m1" "-7200x60")
          (completed compaction "9x60")
          (completed {job_type = "retention";} (progress 0 5))
          (pending relabelledCompaction "0x11 3x35 0x12")
          # A leader that is stuck hands over at 2h30m, and the next one
          # completes its first job half an hour later.
          (start "m2" "-7200x29 stale")
          (pending previousLeader "3x29 stale")
          (start "m3" "_x30 9000x30")
          (pending (on "m3" compaction) "_x30 3x30")
          (completed (on "m3" compaction) "_x36 ${progress 1 3}")
          # A queue that is never empty but moves.
          (start "m4" "-7200x60")
          (pending (on "m4" compaction) "5x60")
          (completed (on "m4" compaction) (progress 0 5))
          # Workers that ask and find no jobs.
          (start "m5" "-7200x60")
          (pending (on "m5" compaction) "0x60")
          (sample "tempo_backend_scheduler_jobs_not_found_total" {machine = "m5";} "0+10x60")
        ];
      at = {
        "30m" = [];
        "1h45m" = [(fires previousLeader)];
        "2h20m" = map fires [compaction previousLeader relabelledCompaction];
        "3h15m" = map fires [compaction relabelledCompaction];
        "4h30m" = [];
      };
    };

  tests = {
    idr-tempo = [
      (spansLost ["tempo" "distributor" "live-store" "backend-worker"])
      spansRefused
      recordsDropped
      (behind {
        alert = "IdrTempoLiveStoreBehind";
        endpoint = "live-store";
        completed = ["tempo_live_store_records_processed_total"];
        normal = 200;
        late = 400;
        summary = server: "The live-store of ${server} has not kept up with Kafka for 15 minutes. Queries miss the latest spans.";
      })
      (keepsFailing "live-store" "IdrTempoBlockCompletionsFailing" "tempo_live_store_failed_completions_total" (server: "The live-store of ${server} keeps failing to complete blocks from its write-ahead log. Its disk may be full or failing."))
      (keepsFailing "tempo" "IdrTempoBlockFlushesFailing" "tempo_live_store_local_failed_flushes_total" (server: "${server} keeps failing to write blocks to its trace storage."))
      queriesFailing
      queriesSlow
    ];
    idr-tempo-scheduler = [
      jobsFailing
      jobsStalled
      (keepsFailing "tempo" "IdrTempoBackendStateNotSaved" "tempo_backend_scheduler_work_flushes_failed_total" (server: "The backend scheduler of ${server} keeps failing to save its jobs. A restart can lose them, including redactions."))
    ];
    idr-tempo-block-builder = [
      (spansLost ["block-builder"])
      (behind {
        alert = "IdrTempoBlockBuilderBehind";
        endpoint = "block-builder";
        completed = ["tempo_block_builder_flushed_blocks" "tempo_block_builder_flushed_blocks_total"];
        # Between two of its writes.
        normal = 600;
        late = 1200;
        summary = server: "The block-builder of ${server} has not kept up with Kafka for 15 minutes. Queries can miss traces that the live-stores no longer keep, and Kafka's retention limits how long the spans last.";
      })
    ];
  };
in {
  _class = "service";
  config.idr.telemetry.alerts = lib.genAttrs groups (name: {tests = tests.${name};});
}
