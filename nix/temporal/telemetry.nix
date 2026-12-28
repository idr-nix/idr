_: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (config.idr) telemetry temporal;
  inherit (temporal) metricsPort traceSampleRatio settings;
  metrics = settings.global.metrics or {};
  prometheus = metrics.prometheus or {};
  listening = telemetry.collecting && metricsPort != null;
  # Temporal selects StatsD ahead of the default Prometheus reporter.
  scrape = listening && (metrics.statsd or null) == null;
  traces = telemetry.collecting && traceSampleRatio > 0 && !(settings ? otel);
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="temporal"'';
  server = "Temporal {{ $labels.source }} on {{ $labels.machine }}";
  slow = metric: labels: seconds: summary: {
    expr = let
      count = "sum by (machine, source) (increase(${metric}_count{${labels}}[5m]))";
      buckets = "sum by (machine, source, le) (rate(${metric}_bucket{${labels}}[5m]))";
    in "histogram_quantile(0.95, ${buckets}) > ${seconds} and ${count} >= 20";
    for = "5m";
    annotations.summary = "${server} ${summary}";
  };
  frontend = ''${own},service_name="frontend"'';
  alerts =
    {
      IdrTemporalScrapeFailed = {
        expr = "up{${own}} == 0";
        for = "2m";
        annotations.summary = "The collector cannot reach the metrics of ${server}.";
      };
    }
    # Tally reports seconds. The OpenTelemetry reporter can change both names and units.
    // lib.optionalAttrs ((metrics.prefix or "") == "" && (prometheus.framework or "tally") == "tally") {
      IdrTemporalFrontendErrors = {
        expr = "sum by (machine, source) (increase(service_errors{${frontend}}[10m])) >= 5";
        annotations.summary = "${server} returned at least five unexpected frontend errors in ten minutes.";
      };
      # Polls and waits routinely take tens of seconds. Measure workflow starts.
      IdrTemporalSlowStarts =
        slow "service_latency" ''${frontend},operation=~"StartWorkflowExecution|SignalWithStartWorkflowExecution"'' "1"
        "takes over a second to start workflows at the 95th percentile.";
      IdrTemporalSlowPersistence =
        slow "persistence_latency" own "0.2"
        "takes over 200 milliseconds for persistence requests at the 95th percentile.";
      IdrTemporalDatabasePoolBusy = {
        expr = "persistence_sql_in_use{${own}} >= 0.9 * (persistence_sql_max_open_conn{${own}} > 0)";
        for = "5m";
        annotations.summary = "${server} uses at least 90% of the {{ $labels.db_kind }} connection pool for {{ $labels.service_name }}.";
      };
      IdrTemporalTaskBacklog = {
        expr = "max by (machine, source, namespace, taskqueue) (approximate_backlog_age_seconds{${own}}) > 300";
        for = "5m";
        annotations.summary = "${server} has tasks waiting over five minutes in {{ $labels.namespace }}/{{ $labels.taskqueue }}. Check worker capacity.";
      };
    };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  options.idr.temporal = {
    metricsPort = mkOption {
      type = types.nullOr (types.ints.between 1 65535);
      default = 8000;
      description = "Loopback Prometheus port when a collector runs. Set null to manage metrics entirely through settings.global.metrics.";
    };
    traceSampleRatio = mkOption {
      type = types.numbers.between 0 1;
      default = 0.01;
      description = "Fraction of new traces to send to the local collector. Existing traces inherit their parent's sampling decision. Zero disables IDR tracing, as does supplying settings.otel.";
    };
  };

  config = {
    idr.temporal.settings = mkIf listening {
      global.metrics.prometheus.listenAddress = "127.0.0.1:${toString metricsPort}";
    };
    idr.telemetry = {
      traces.temporal = mkIf traces {};
      metrics.temporal = mkIf scrape {
        format = "prometheus";
        tcp = {
          port = metricsPort;
          path = prometheus.handlerPath or "/metrics";
        };
      };
      alerts.idr-temporal.rules = mkIf scrape (lib.mapAttrsRecursive (_: mkDefault) alerts);
    };
    systemd.service.environment = mkIf (traces && telemetry.otlp.grpc != null) {
      OTEL_TRACES_EXPORTER = mkDefault "otlp";
      OTEL_EXPORTER_OTLP_TRACES_ENDPOINT = mkDefault "http://${telemetry.otlp.grpc}";
      OTEL_TRACES_SAMPLER = mkDefault "parentbased_traceidratio";
      OTEL_TRACES_SAMPLER_ARG = mkDefault (builtins.toJSON traceSampleRatio);
    };
  };
}
