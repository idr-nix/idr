{
  top,
  host,
}: {
  config,
  lib,
  name,
  ...
}: let
  cfg = config.idr.livekit;
  settings = cfg.settings;
  metrics = lib.defaultTo {} (settings.prometheus or null);
  # The server gives the deprecated setting precedence over prometheus.port.
  legacy = lib.defaultTo 0 (settings.prometheus_port or null);
  port =
    if legacy == 0
    then lib.defaultTo 0 (metrics.port or null)
    else legacy;
  valid = lib.types.ints.between 0 65535;
  address =
    if host == "localhost"
    then "127.0.0.1"
    else top.idr-lib.listenerAddress host;
  # Across namespaces the collector sends a GET without credentials.
  scrape = valid.check port && port > 0 && address != null && lib.elem (metrics.username or null) [null ""] && lib.elem (metrics.password or null) [null ""];
  unit = config.systemd.unitName or name;
  withMesh = config.idr.mesh.enable;
  cluster =
    if withMesh
    then config.idr.mesh.id
    else unit;
  own = "source=${builtins.toJSON unit}";
  api = ''${own},endpoint="livekit"'';
  mesh = ''source="idr-mesh",workload=${builtins.toJSON unit}'';
  instance = "{{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);

  alerts = {
    IdrLivekitScrapeFailed = {
      expr = "up{${api}} == 0";
      for = "5m";
      annotations.summary = "The collector cannot reach the LiveKit metrics of ${instance}.";
    };
    IdrLivekitNodeStalled = {
      expr = ''up{${api}} == 1 and on (machine) idr_mesh_readiness_check_pass{${mesh},check="livekit"} == 0'';
      for = "2m";
      annotations.summary = "LiveKit ${instance} serves metrics but fails its health check. Check node updates and the Redis connection.";
    };
    IdrLivekitApiErrors = {
      expr = ''sum by (machine, source, method) (increase(livekit_node_twirp_request_status{${api},status="5xx"}[10m])) >= 5'';
      annotations.summary = "LiveKit ${instance} has returned at least five server errors for {{ $labels.method }} in ten minutes.";
    };
    IdrLivekitWebhookFailed = {
      # A counter for a particular failure appears on its first occurrence.
      # increase alone would miss that first failed delivery.
      expr = let
        failures = ''livekit_webhook_dispatch_total{${api},status=~"failure|drop"}'';
      in ''sum by (machine, source, status, reason) (increase(${failures}[10m]) > 0 or (${failures} unless ${failures} offset 10m)) > 0'';
      annotations.summary = "LiveKit ${instance} failed to deliver webhooks ({{ $labels.status }}).";
    };
    IdrLivekitPacketLoss = {
      expr = let
        samples = suffix: "sum by (machine, source, direction) (rate(livekit_packet_loss_percent_${suffix}{${api}}[5m]))";
      in "${samples "sum"} / ${samples "count"} > 5";
      for = "10m";
      annotations.summary = "LiveKit ${instance} has sustained mean {{ $labels.direction }} packet loss above 5%.";
    };
  };

  # Several LiveKit instances can share a host and report its entire CPU
  # budget. Count that budget once, and reserve the largest host for failure.
  replicated = ''livekit_cluster=${builtins.toJSON cluster},endpoint="livekit"'';
  budgets = "max by (livekit_cluster, machine) (go_sched_gomaxprocs_threads{${replicated}})";
  capacity = {
    IdrLivekitFailoverCapacity = {
      expr = "sum by (livekit_cluster) (rate(process_cpu_seconds_total{${replicated}}[5m])) >= sum by (livekit_cluster) (${budgets}) - max by (livekit_cluster) (${budgets})";
      for = "10m";
      annotations.summary = "LiveKit {{ $labels.livekit_cluster }} would exhaust its observed CPU budget after losing its largest machine.";
    };
  };

  files = ''${own},endpoint="files"'';
  rotation = {
    IdrLivekitActivationMetricsMissing = {
      expr = ''time() - node_textfile_mtime_seconds{${files},file=~"(.*/)?livekit-rotation[.]prom"} > 240 or (up{${files}} unless on (machine, source) idr_livekit_activation_checks_total{${files}})'';
      for = "2m";
      annotations.summary = "Key activation metrics for LiveKit ${instance} are stale or missing.";
    };
    IdrLivekitRotationDelayed = {
      expr = "idr_livekit_rotation_pending{${files}} == 1";
      for = "3h";
      annotations.summary = "LiveKit ${instance} has waited three hours to activate the key for {{ $labels.client }}.";
    };
    IdrLivekitRotationExpiry = {
      expr = "idr_livekit_rotation_started_timestamp_seconds{${files}} + idr_livekit_rotation_retention_seconds{${files}} - time() < 10800 and idr_livekit_rotation_pending{${files}} == 1";
      annotations.summary = "LiveKit ${instance} estimates less than three hours of key overlap left for {{ $labels.client }} while activation is pending.";
    };
    IdrLivekitActivationFailing = {
      expr = "increase(idr_livekit_activation_failures_total{${files}}[15m]) > 3";
      for = "5m";
      annotations.summary = "LiveKit ${instance} repeatedly failed to check credential activation.";
    };
    IdrLivekitActivationBusy = {
      expr = "rate(idr_livekit_activation_cpu_seconds_total{${files}}[10m]) > 0.05 or rate(idr_livekit_activation_seconds_total{${files}}[10m]) > 0.9";
      for = "10m";
      annotations.summary = "LiveKit ${instance} spends over 5% of a CPU or 90% of the time checking credential activation.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config.assertions = [
    {
      assertion = valid.check port && (port == 0 || !lib.elem port [settings.port settings.rtc.tcp_port]);
      message = "LiveKit on ${unit} needs a Prometheus port from 1 to 65535 distinct from its API and ICE/TCP ports, or 0 to disable it.";
    }
  ];

  config.idr.telemetry = {
    labels.livekit_cluster = cluster;
    metrics.livekit = lib.mkIf scrape {
      format = "prometheus";
      tcp = {
        inherit address port;
        interval = "15s";
      };
    };
    alerts.idr-livekit.rules = lib.mkIf scrape (defaults alerts);
    alerts."idr-livekit-capacity-${cluster}".rules = lib.mkIf (scrape && cfg.replicas.enable) (defaults capacity);
    alerts.idr-livekit-rotation.rules = lib.mkIf (cfg.clients != {}) (defaults rotation);
    dashboards.livekit = lib.mkIf scrape {
      file = builtins.toFile "livekit-dashboard.json" (builtins.toJSON (import ./dashboard.nix {inherit lib withMesh;}));
      sourceVariable = "source";
      folder = lib.mkDefault "LiveKit";
      inputs.metrics.signal = "metrics";
      inputs.mesh = lib.mkIf withMesh {
        source = "idr-mesh";
        signal = "metrics";
        optional = true;
      };
    };
  };
}
