# The default alerts on Loki's own metrics.
{
  unit,
  # Whether the service runs as idr's replicas, or as one instance alone.
  replicas,
  single,
  # A value of Loki's settings by its path, or the fallback.
  settingOr,
}: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh;
  inherit (config.idr.telemetry) collecting;
  inherit (import ../telemetry/promql.nix {inherit lib;}) either eitherRouteAndStatus value;
  own = ''source=${builtins.toJSON unit},endpoint="loki"'';
  server = "Loki {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "sum by (machine, source)";

  byRoute = "sum by (machine, source, route, exported_route)";
  route = value "route";

  # The routes of the HTTP API, also below server.http_path_prefix. Probes and
  # gRPC methods have other names, and a tail lasts as long as its client.
  api = label: ''${label}=~".*(loki_api_v1|api_prom)_.+|.*otlp_v1_logs",${label}!~".*_tail"'';
  pushes = label: ''${label}=~".*(loki_api_v1_push|api_prom_push|otlp_v1_logs)"'';
  reads = label: ''${label}=~".*(loki_api_v1|api_prom)_.+",${label}!~".*_(push|tail)"'';
  slow = {
    routes,
    share,
    summary,
  }: let
    requests = series: matchers: "${byRoute} (${either "route" routes (selector: "increase(loki_request_duration_seconds_${series}{${own},${selector}${matchers}}[15m])")})";
    # Prometheus 3 stores Loki's le="5" as "5.0".
    fast = requests "bucket" '',le=~"5([.]0)?"'';
    all = requests "count" "";
  in {
    expr = ''
      1 - ${fast} / ${all} > ${share}
      and ${all} >= 20
    '';
    for = "15m";
    annotations = {inherit summary;};
  };

  started = "process_start_time_seconds{${own}}";
  # Whether a counter rose within the seconds. increase() does not count the
  # value that the first scrape finds. In a process younger than the window,
  # all of it is recent.
  rose = counter: seconds: ''
    ${byInstance} (
      increase(${counter}[${toString seconds}s]) > 0
      or ${counter} > 0 and on (machine, source) time() - ${started} < ${toString seconds}
    )'';
  # As rose, for a counter whose series appears only with its first event. The
  # series counts as 0 before that only if a scrape of Loki then succeeded.
  # Loki's own labels tell the series apart, as the operator's can change.
  occurred = counter: labels: seconds: let
    series = lib.concatMapStringsSep ", " (label: "${label}, exported_${label}") labels;
  in ''
    ${rose counter seconds}
    or ${byInstance} (
      ${counter} > 0
      unless on (machine, source, ${series}) ${counter} offset ${toString seconds}s > 0
      and on (machine, source) ${started} offset ${toString seconds}s
    )
  '';

  # The share of the disk in use at which Loki refuses writes. 0 turns that
  # off, and the usage then stays 0. The label marks only another limit than
  # the default, so that each instance has one rule with its own limit.
  walLimit = settingOr ["ingester" "wal" "disk_full_threshold"] 0.9;
  # Loki takes only a number. Anything else can be a secret's reference, which
  # must not reach a label.
  customWalLimit = (lib.isInt walLimit || lib.isFloat walLimit) && !lib.elem walLimit [0 0.9];
  walDiskFull = limit: label: let
    selector = ''${own},idr_loki_wal_limit="${label}"'';
  in {
    # Loki counts the start of a refusal, not its duration. The range bridges
    # short gaps between scrapes.
    expr = ''
      ${rose "loki_ingester_wal_disk_full_failures_total{${selector}}" 900}
      or ${byInstance} (last_over_time(loki_ingester_wal_disk_usage_percent{${selector}}[5m]) >= ${limit})
    '';
    annotations.summary = ''The disk with the write-ahead log of ${server} reached {{ "${limit}" | humanizePercentage }} usage, where Loki refuses new logs, or ran out of space in the last 15 minutes.'';
  };

  # Loki's default. The time between the runs of another is unknown here.
  knownInterval = lib.elem (settingOr ["compactor" "compaction_interval"] "10m") ["10m" "10m0s" "600s"];
  ringStore = settingOr ["compactor" "compactor_ring" "kvstore" "store"] (settingOr ["common" "ring" "kvstore" "store"] null);
  # Only one replica compacts, and the others report no success. The label
  # tells clusters of one source name apart, and from instances that the rule
  # does not know.
  compaction =
    if !knownInterval
    then null
    else if replicas
    then {
      group = "idr-loki-compaction-${mesh.id}";
      label = mesh.id;
      selector = ''idr_loki_compactor="${mesh.id}",endpoint="loki"'';
      by = "by (idr_loki_compactor)";
      name = "The Loki cluster ${unit} with mesh ID ${mesh.id}";
    }
    else if single && ringStore == "inmemory"
    then {
      group = "idr-loki-compaction";
      label = "single";
      selector = ''${own},idr_loki_compactor="single"'';
      by = "by (machine, source)";
      name = server;
    }
    else null;
in {
  _class = "service";
  config.idr.telemetry = lib.mkIf collecting {
    labels =
      lib.optionalAttrs (compaction != null) {idr_loki_compactor = compaction.label;}
      // lib.optionalAttrs customWalLimit {idr_loki_wal_limit = builtins.toJSON walLimit;};
    # A ruler takes a group of one name only if every machine with the source
    # declares it alike. What depends on the settings has its own group.
    alerts = lib.mkMerge [
      {
        idr-loki.rules = defaults {
          IdrLokiRequestsFailing = let
            requests = status: "${byRoute} (${eitherRouteAndStatus api status (selector: "increase(loki_request_duration_seconds_count{${own},${selector}}[10m])")})";
            failed = requests ''=~"5.."'';
          in {
            # Client errors count as neither, so that they do not hide failures.
            expr = ''
              ${failed} / ${requests ''=~"[1235].."''} > 0.05
              and ${failed} >= 5
            '';
            for = "15m";
            annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${route} with a server error, not counting client errors.";
          };
          IdrLokiPushesSlow = slow {
            routes = pushes;
            share = "0.1";
            summary = "${server} takes more than 5 seconds for {{ $value | humanizePercentage }} of the pushes to ${route}.";
          };
          # A query over much data takes long on a healthy server too.
          IdrLokiQueriesSlow = slow {
            routes = reads;
            share = "0.5";
            summary = "${server} takes more than 5 seconds for {{ $value | humanizePercentage }} of the requests to ${route}.";
          };
          IdrLokiEntriesRejected = {
            # Without the tenant, a name that the client chooses.
            expr = "sum by (machine, source, reason, exported_reason) (increase(loki_discarded_samples_total{${own}}[10m])) >= 100";
            for = "15m";
            annotations.summary = ''${server} rejected {{ $value | printf "%.0f" }} log entries in 10 minutes (${value "reason"}). A collector can send some of them again, and the others are lost.'';
          };
          IdrLokiFlushesFailing = {
            # A flush to a store that hangs fails only after
            # ingester.flush_op_timeout, 10 minutes by default, and a delay.
            expr = "${byInstance} (increase(loki_ingester_chunks_flush_failures_total{${own}}[15m])) > 0";
            for = "20m";
            annotations.summary = "${server} keeps failing to write chunks to its object store. They stay in its memory and write-ahead log.";
          };
          IdrLokiWalDiskFull = walDiskFull "0.9" "";
          IdrLokiWalCorrupted = {
            # Loki finds corruption while it starts, and its replay can take
            # longer than an hour.
            expr = occurred "loki_ingester_wal_corruptions_total{${own}}" ["type"] 3600;
            annotations.summary = "${server} found corruption in its write-ahead log when it started. Recent logs that it had not flushed can be missing.";
          };
          # Without the rule group, whose label has the path of its file.
          IdrLokiRuleEvaluationsFailing = {
            expr = "${byInstance} (increase(loki_prometheus_rule_evaluation_failures_total{${own}}[15m])) > 0";
            for = "20m";
            annotations.summary = "The ruler of ${server} keeps failing to evaluate rules. Their alerts may not fire.";
          };
          IdrLokiRuleEvaluationsMissed = {
            expr = "${byInstance} (increase(loki_prometheus_rule_group_iterations_missed_total{${own}}[15m])) > 0";
            for = "20m";
            annotations.summary = "The ruler of ${server} keeps skipping evaluations, because rule groups take longer than their interval.";
          };
          IdrLokiNotificationsDropped = {
            # The alert leaves out the Alertmanager, whose URL can hold
            # credentials.
            expr = occurred "loki_prometheus_notifications_dropped_total{${own}}" ["user" "alertmanager"] 900;
            annotations.summary = "The ruler of ${server} dropped alert notifications to an Alertmanager in the last 15 minutes.";
          };
        };
      }
      (lib.optionalAttrs customWalLimit {
        "idr-loki-wal-${lib.replaceStrings ["."] ["_"] (builtins.toJSON walLimit)}".rules = defaults {
          IdrLokiWalDiskFull =
            walDiskFull (builtins.toJSON walLimit) (builtins.toJSON walLimit)
            # promtool takes rules of one name and the same labels for
            # duplicates, whatever their expressions.
            // {labels.idr_loki_wal_limit = builtins.toJSON walLimit;};
        };
      })
      # mkIf would evaluate the group's name without a compaction.
      (lib.optionalAttrs (compaction != null) {
        ${compaction.group}.rules = defaults {
          IdrLokiCompactionStalled = {
            # An instance reports 0 until its first success. The wait covers
            # that of a new leader, which starts one interval after its
            # election. Without a leader no time advances either. The range
            # bridges short gaps between scrapes.
            expr = "max ${compaction.by} (max_over_time(loki_boltdb_shipper_compact_tables_operation_last_successful_run_timestamp_seconds{${compaction.selector}}[5m])) < time() - 1800";
            for = "90m";
            annotations.summary = "${compaction.name} has not compacted its index for at least 90 minutes, which it does every 10 minutes.";
          };
        };
      })
    ];
  };
}
