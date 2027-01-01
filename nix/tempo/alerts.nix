# The default alerts on Tempo's own metrics.
{
  unit,
  # The names of the groups below for the components that the service runs.
  groups,
}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either eitherRouteAndStatus value;

  # Endpoints that a component's metrics come from: its own with replicas, or
  # that of the single process.
  from = endpoints: ''source=${builtins.toJSON unit},endpoint=~"${lib.concatStringsSep "|" endpoints}"'';
  server = "Tempo {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "by (machine, source)";
  by = label: "by (machine, source, endpoint, ${label}, exported_${label})";

  # Whether a counter rose within the seconds. Its series can appear with the
  # first event, which increase() does not count. That event is recent if the
  # process is, or if a scrape at the start of the range lacked the series. The
  # sums stay equal when the operator's labels change.
  rose = {
    grouping,
    own,
    metric,
    selector ? "",
    seconds,
  }: let
    counter = "${metric}{${own},${selector}}";
    started = "process_start_time_seconds{${own}}";
    range = "${toString seconds}s";
  in ''
    sum ${grouping} (
      increase(${counter}[${range}]) > 0
      or ${counter} > 0 and on (machine, source, endpoint) time() - ${started} < ${toString seconds}
    )
    or sum ${grouping} (${counter}) > (
      sum ${grouping} (${counter} offset ${range})
      or 0 * sum ${grouping} (${counter}) and on (machine, source, endpoint) ${started} offset ${range}
    )
  '';

  # Without the tenant, a name that the client chooses.
  discards = own: {
    # Tempo finds these after it has acknowledged the spans, so no sender
    # learns of them.
    IdrTempoSpansLost = {
      expr = either "reason" (label: ''${label}=~"trace_too_large|trace_too_large_to_compact|live_traces_exceeded|unknown_error"'') (selector:
        rose {
          inherit own selector;
          grouping = by "reason";
          metric = "tempo_discarded_spans_total";
          seconds = 900;
        });
      annotations.summary = "${server} dropped spans that it had already accepted in the last 15 minutes (${value "reason"}). Their traces are incomplete.";
    };
  };

  # The range is shorter than the wait, so that only repeated failures count.
  keepsFailing = own: metric: summary: {
    expr = "sum ${byInstance} (increase(${metric}{${own}}[15m])) > 0";
    for = "20m";
    annotations = {inherit summary;};
  };

  # Whether the component's consumer falls behind its Kafka partition or stalls.
  # The age of the records changes only when it reads one: it stays high after
  # the last of them, and low or absent in a stall. So only unread records
  # count, either old ones or those of which none gets completed.
  behind = {
    own,
    seconds,
    # The names of a counter of completed work.
    completed,
    summary,
  }: let
    unread = "max ${byInstance} (tempo_ingest_group_partition_lag{${own}}) > 0";
    progress = lib.concatMapStringsSep " or " (metric:
      rose {
        inherit own metric;
        grouping = "by (machine, source, endpoint)";
        seconds = 300;
      })
    completed;
  in {
    expr = ''
      ${unread} and max ${byInstance} (tempo_ingest_group_partition_lag_seconds{${own}}) > ${toString seconds}
      or ${unread} unless on (machine, source) (${progress})
    '';
    for = "15m";
    annotations = {inherit summary;};
  };
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting. A single instance and
  # replicas declare idr-tempo alike.
  config.idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting (lib.getAttrs groups {
    idr-tempo.rules = let
      liveStore = from ["tempo" "live-store"];
      frontend = from ["tempo"];
      # The queries of the HTTP API, also below http_api_prefix, without the
      # requests that they cause from the frontend to the queriers. Streams
      # over gRPC have other names.
      queries = label: ''${label}=~"(.*_)?api_(v2_)?(traces|search|metrics)(_.+)?",${label}!~"(.*_)?querier_api_.+"'';
    in
      defaults (discards (from ["tempo" "distributor" "live-store" "backend-worker"])
        // {
          IdrTempoSpansRefused = {
            expr = "sum ${by "reason"} (${either "reason" (label: ''${label}=~"rate_limited|invalid_trace_id|invalid_span_id"'') (selector: "increase(tempo_discarded_spans_total{${from ["tempo" "distributor"]},${selector}}[10m])")}) >= 100";
            for = "15m";
            annotations.summary = ''${server} refused {{ $value | printf "%.0f" }} spans in 10 minutes (${value "reason"}).'';
          };
          IdrTempoRecordsDropped = {
            # A live-store that starts skips records that are too old for it.
            expr = either "reason" (label: ''${label}!="too_old"'') (selector:
              rose {
                inherit selector;
                own = liveStore;
                grouping = by "reason";
                metric = "tempo_live_store_records_dropped_total";
                seconds = 900;
              });
            annotations.summary = "The live-store of ${server} dropped records from Kafka in the last 15 minutes (${value "reason"}). Queries for recent traces can miss spans.";
          };
          IdrTempoLiveStoreBehind = behind {
            own = liveStore;
            seconds = 300;
            completed = ["tempo_live_store_records_processed_total"];
            summary = "The live-store of ${server} has not kept up with Kafka for 15 minutes. Queries miss the latest spans.";
          };
          IdrTempoBlockCompletionsFailing = keepsFailing liveStore "tempo_live_store_failed_completions_total" "The live-store of ${server} keeps failing to complete blocks from its write-ahead log. Its disk may be full or failing.";
          # Only a live-store without Kafka writes the blocks that last.
          IdrTempoBlockFlushesFailing = keepsFailing liveStore "tempo_live_store_local_failed_flushes_total" "${server} keeps failing to write blocks to its trace storage.";
          IdrTempoQueriesFailing = let
            requests = status: "sum ${by "route"} (${eitherRouteAndStatus queries status (selector: "increase(tempo_request_duration_seconds_count{${frontend},${selector}}[10m])")})";
            failed = requests ''=~"5.."'';
          in {
            # Client errors count as neither, so that they do not hide failures.
            expr = ''
              ${failed} / ${requests ''=~"[1235].."''} > 0.05
              and ${failed} >= 5
            '';
            for = "15m";
            annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${value "route"} with a server error, not counting client errors.";
          };
          IdrTempoQueriesSlow = let
            requests = series: matchers: "sum ${by "route"} (${either "route" queries (routes: "increase(tempo_request_duration_seconds_${series}{${frontend},${routes}${matchers}}[15m])")})";
            # Prometheus 3 stores Tempo's le="10" as "10.0".
            fast = requests "bucket" '',le=~"10([.]0)?"'';
            all = requests "count" "";
          in {
            # A search over much data takes long on a healthy server too.
            expr = ''
              1 - ${fast} / ${all} > 0.5
              and ${all} >= 20
            '';
            for = "15m";
            annotations.summary = "${server} takes more than 10 seconds for {{ $value | humanizePercentage }} of the requests to ${value "route"}.";
          };
        });

    idr-tempo-scheduler.rules = let
      own = from ["tempo"];
    in
      defaults {
        IdrTempoBackendJobsFailing = {
          # A worker that stops fails its job, which a later one makes up for.
          # The range covers jobs that run once an hour.
          expr = "sum ${by "job_type"} (increase(tempo_backend_scheduler_jobs_failed_total{${own}}[90m])) > 0";
          for = "2h";
          annotations.summary = "Backend jobs of ${server} have kept failing for 2 hours (${value "job_type"}). Queries can slow down, and expired traces can stay in the storage.";
        };
        IdrTempoBackendJobsStalled = let
          completed = rose {
            inherit own;
            grouping = by "job_type";
            metric = "tempo_backend_scheduler_jobs_completed_total";
            seconds = 3600;
          };
        in {
          expr = "sum ${by "job_type"} (tempo_backend_scheduler_jobs_pending{${own}}) > 0 unless (${completed})";
          for = "1h";
          annotations.summary = "${server} has had backend jobs waiting for an hour and completed none (${value "job_type"}). Its backend workers may be stuck or unable to reach the scheduler.";
        };
        IdrTempoBackendStateNotSaved = keepsFailing own "tempo_backend_scheduler_work_flushes_failed_total" "The backend scheduler of ${server} keeps failing to save its jobs. A restart can lose them, including redactions.";
      };

    idr-tempo-block-builder.rules = let
      own = from ["block-builder"];
    in
      defaults (discards own
        // {
          # It writes every 5 minutes by default, and the live-stores keep the
          # last 20 minutes. Failed writes show only here, as it then commits no
          # offset.
          IdrTempoBlockBuilderBehind = behind {
            inherit own;
            seconds = 900;
            # OpenMetrics adds the suffix to Tempo's name.
            completed = ["tempo_block_builder_flushed_blocks" "tempo_block_builder_flushed_blocks_total"];
            summary = "The block-builder of ${server} has not kept up with Kafka for 15 minutes. Queries can miss traces that the live-stores no longer keep, and Kafka's retention limits how long the spans last.";
          };
        });
  });
}
