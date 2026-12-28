enabled: {
  config,
  lib,
  name,
  ...
}: let
  inherit (config.idr) telemetry;
  inherit (config.idr.weaviate) settings;
  metrics = enabled settings.PROMETHEUS_MONITORING_ENABLED;
  debug = enabled (settings.DEBUG_ENDPOINTS_ENABLED or false);
  traces =
    enabled (settings.EXPERIMENTAL_OTEL_ENABLED or false)
    && (settings.EXPERIMENTAL_OTEL_EXPORTER_OTLP_PROTOCOL or "grpc") == "grpc"
    && !(settings ? EXPERIMENTAL_OTEL_EXPORTER_OTLP_ENDPOINT);
  unit = config.systemd.unitName or name;
  port = import ./port.nix {inherit lib unit settings;};
  own = ''source=${builtins.toJSON unit},endpoint="weaviate"'';
  server = "Weaviate {{ $labels.source }} on {{ $labels.machine }}";
  alerts = {
    IdrWeaviateScrapeFailed = {
      expr = "up{${own}} == 0";
      for = "5m";
      annotations.summary = "The collector cannot reach the metrics of ${server}.";
    };
    IdrWeaviateReadOnlyShards = {
      expr = ''weaviate_index_shards_total{${own},status="READONLY"} > 0'';
      for = "5m";
      annotations.summary = "${server} has read-only shards. Check disk and memory pressure.";
    };
    IdrWeaviateSlowSearches = {
      expr = let
        searches = suffix: "sum by (machine, source) (increase(queries_durations_ms_${suffix}[5m]))";
        count = searches "count{${own}}";
        fast = searches ''bucket{${own},le=~"1000([.]0)?"}'';
      in "${count} >= 20 and ${fast} / ${count} < 0.95";
      for = "5m";
      annotations.summary = "Over 5% of searches on ${server} take longer than a second.";
    };
    IdrWeaviateMemoryRejections = {
      expr = "increase(weaviate_vector_index_memory_allocation_rejected_total{${own}}[10m]) > 0";
      annotations.summary = "${server} rejected vector indexing work for lack of memory.";
    };
    IdrWeaviateCpuBusy = {
      expr = "rate(process_cpu_seconds_total{${own}}[5m]) / go_sched_gomaxprocs_threads{${own}} > 0.9";
      for = "10m";
      annotations.summary = "${server} is using over 90% of its Go CPU budget.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config = {
    idr.weaviate.settings = {
      PROMETHEUS_MONITORING_ENABLED = lib.mkDefault telemetry.collecting;
      PROMETHEUS_MONITORING_GROUP = lib.mkDefault true;
      # DEBUG_ENDPOINTS_ENABLED gates requests. Only GO_PROFILING_DISABLE closes the listener.
      GO_PROFILING_DISABLE = lib.mkDefault (!debug);
    };
    idr.telemetry = {
      metrics.weaviate = lib.mkIf metrics {
        format = "prometheus";
        tcp.port = port "PROMETHEUS_MONITORING_PORT" 2112;
      };
      alerts.idr-weaviate.rules = lib.mkIf metrics (lib.mapAttrsRecursive (_: lib.mkDefault) alerts);
      profiles.weaviate = lib.mkIf (debug && !enabled settings.GO_PROFILING_DISABLE) {
        tcp.port = port "GO_PROFILING_PORT" 6060;
      };
      traces.weaviate = lib.mkIf traces {};
    };
    systemd.service.environment = lib.mkIf (traces && telemetry.otlp.grpc != null) {
      EXPERIMENTAL_OTEL_EXPORTER_OTLP_ENDPOINT = lib.mkDefault telemetry.otlp.grpc;
    };
  };
}
