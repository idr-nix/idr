_: {
  config,
  lib,
  name,
  ...
}: let
  inherit (config.idr) telemetry;
  inherit (config.idr.continuwuity.settings) global;
  metrics = global.allow_otlp_metrics or false;
  traces = global.allow_otlp or false;
  mesh = config.idr.mesh.enable;
  unit = builtins.toJSON (config.systemd.unitName or name);
  own = "source=${unit}";
  server = "Continuwuity {{ $labels.source }} on {{ $labels.machine }}";
  # Sync requests can wait for new events. Measure the path that accepts sends.
  sendRoute = ''http_route=~"/_matrix/client/[^/]+/rooms/[^/]+/send/.*"'';
  busy = source: interval: "rate(continuwuity_tokio_worker_busy_time_seconds_total{${source}}[${interval}]) / continuwuity_tokio_workers{${source}}";
  alerts =
    {
      IdrContinuwuityClientErrors = {
        expr = ''sum by (machine, source) (increase(http_server_request_duration_seconds_count{${own},http_route=~"/_matrix/client/.*",http_response_status_code=~"5.."}[10m])) >= 5'';
        annotations.summary = "${server} returned at least five client API server errors in ten minutes.";
      };
      IdrContinuwuitySlowSends = {
        expr = let
          count = "sum by (machine, source) (increase(http_server_request_duration_seconds_count{${own},${sendRoute}}[5m]))";
          elapsed = "sum by (machine, source, le) (rate(http_server_request_duration_seconds_bucket{${own},${sendRoute}}[5m]))";
        in "histogram_quantile(0.95, ${elapsed}) > 2 and ${count} >= 20";
        for = "5m";
        annotations.summary = "The 95th percentile of room event send latency on ${server} exceeds two seconds.";
      };
      IdrContinuwuitySenderBacklog = {
        expr = "continuwuity_sender_queue_depth{${own}} > 100";
        for = "10m";
        annotations.summary = "${server} has over 100 messages waiting for sender workers.";
      };
      IdrContinuwuityDeliveryFailures = {
        expr = let
          deliveries = filter: ''sum by (machine, source, destination) (increase(continuwuity_sender_transaction_duration_seconds_count{${own},destination=~"appservice|federation"${filter}}[10m]))'';
          failed = deliveries '',outcome="failure"'';
        in "${failed} >= 5 and ${failed} / ${deliveries ""} > 0.5";
        annotations.summary = "${server} failed over half of its outgoing {{ $labels.destination }} transactions in ten minutes.";
      };
      IdrContinuwuityWorkersBusy = {
        expr = "${busy own "5m"} > 0.9";
        for = "10m";
        annotations.summary = "The runtime workers of ${server} spend over 90% of their time busy.";
      };
    }
    // lib.optionalAttrs mesh {
      # Standby candidates neither run the server nor export its metrics.
      IdrContinuwuityMetricsMissing = {
        expr = ''idr_mesh_workload_active{source="idr-mesh",workload=${unit}} == 1 unless on (machine) present_over_time(continuwuity_sender_queue_depth{${own}}[3m])'';
        for = "2m";
        annotations.summary = "Continuwuity {{ $labels.workload }} runs on {{ $labels.machine }} but its metrics are missing.";
      };
    };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config = {
    # Continuwuity serves its Prometheus endpoint on the client API listener.
    idr.continuwuity.settings.global.allow_otlp_metrics = lib.mkDefault telemetry.collecting;
    idr.telemetry = {
      metrics.continuwuity = lib.mkIf metrics {};
      traces.continuwuity = lib.mkIf traces {};
      alerts.idr-continuwuity.rules = lib.mkIf metrics (lib.mapAttrsRecursive (_: lib.mkDefault) alerts);
      # Existing sessions can keep working while new logins or calls fail.
      alerts.idr-continuwuity-logs = {
        language = "logql";
        rules.IdrContinuwuityOidcDiscoveryFailed = lib.mkIf (global ? oauth.oidc) {
          expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${own}} |= "OIDC discovery failed, retrying" [3m])) > 0'';
          for = lib.mkDefault "5m";
          annotations.summary = lib.mkDefault "${server} keeps retrying OIDC discovery. New sign-ins are unavailable.";
        };
        rules.IdrContinuwuityWebhookRejected = lib.mkIf (global ? matrix_rtc.livekit) {
          expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${own}} |= "Rejected LiveKit webhook" [10m])) >= 3'';
          annotations.summary = lib.mkDefault "${server} rejected at least three LiveKit webhooks in ten minutes. Check the signing key.";
        };
      };
      dashboards.continuwuity = lib.mkIf metrics {
        file = builtins.toFile "continuwuity-dashboard.json" (builtins.toJSON (import ./dashboard.nix {inherit lib mesh sendRoute busy;}));
        sourceVariable = "source";
        folder = lib.mkDefault "Matrix";
        inputs.metrics.signal = "metrics";
        inputs.mesh = lib.mkIf mesh {
          source = "idr-mesh";
          signal = "metrics";
          optional = true;
        };
      };
    };
    systemd.service.environment = lib.mkIf ((metrics || traces) && telemetry.otlp.http != null) {
      OTEL_EXPORTER_OTLP_ENDPOINT = lib.mkDefault "http://${telemetry.otlp.http}";
      OTEL_EXPORTER_OTLP_PROTOCOL = lib.mkDefault "http/protobuf";
      OTEL_METRIC_EXPORT_INTERVAL = lib.mkIf metrics (lib.mkDefault "15000");
    };
  };
}
