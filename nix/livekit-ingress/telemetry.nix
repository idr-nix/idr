_: {
  config,
  lib,
  name,
  ...
}: let
  port = config.idr.livekit-ingress.settings.prometheus_port or 0;
  unit = config.systemd.unitName or name;
  source = "source=${builtins.toJSON unit}";
  worker = ''${source},endpoint="livekit-ingress"'';
  mesh = ''source="idr-mesh",workload=${builtins.toJSON unit}'';
  withMesh = config.idr.mesh.enable;
  instance = "{{ $labels.source }} on {{ $labels.machine }}";
  alerts = {
    IdrLivekitIngressScrapeFailed = {
      expr = "up{${worker}} == 0";
      for = "5m";
      annotations.summary = "The collector cannot reach LiveKit Ingress metrics for ${instance}.";
    };
    IdrLivekitIngressRedisUnavailable = {
      expr = ''up{${worker}} == 1 and on (machine) idr_mesh_readiness_check_pass{${mesh},check="livekit-ingress-redis"} == 0'';
      for = "2m";
      annotations.summary = "LiveKit Ingress ${instance} fails its Redis check.";
    };
    IdrLivekitIngressPublishFailed = {
      # The first failure creates the counter with a value of one.
      expr = let
        failed = ''livekit_ingress_publish_status{${worker},status=~"5xx|internal"}'';
      in "increase(${failed}[10m]) > 0 or (${failed} > 0 unless ${failed} offset 10m)";
      annotations.summary = "LiveKit Ingress ${instance} failed to start a {{ $labels.type }} publication ({{ $labels.status }}).";
    };
    IdrLivekitIngressSlowMedia = {
      expr = let
        samples = suffix: "sum by (machine, source, ingress_type, track) (increase(livekit_ingress_packet_latency_seconds_${suffix}[10m]))";
        total = samples "count{${worker}}";
        fast = samples ''bucket{${worker},le="1.28"}'';
      in "${total} >= 100 and ${fast} / ${total} < 0.9";
      for = "5m";
      annotations.summary = "Over 10% of sampled {{ $labels.track }} packets take longer than 1.28 seconds through LiveKit Ingress ${instance} ({{ $labels.ingress_type }}).";
    };
    IdrLivekitIngressCpuPressure = {
      expr = "livekit_node_cpu_load{${worker}} > 0.8";
      for = "10m";
      annotations.summary = "LiveKit Ingress ${instance} reports sustained CPU usage above 80%.";
    };
    IdrLivekitIngressDrainDelayed = {
      expr = ''sum by (machine, source) (livekit_ingress_requests{${worker}}) > 0 and on (machine) idr_mesh_roll_phase{${mesh},phase="draining"} == 1'';
      for = "3h";
      annotations.summary = "LiveKit Ingress ${instance} has spent three hours draining active streams.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry = lib.mkIf ((lib.types.ints.between 1 65535).check port) {
    metrics.livekit-ingress = {
      format = "prometheus";
      tcp = {
        address = "::1";
        inherit port;
        interval = "15s";
      };
    };
    alerts.idr-livekit-ingress.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    # publish_status covers RTMP and WHIP admission. Handlers also report
    # URL pull failures and failures after admission in the journal.
    alerts.idr-livekit-ingress-logs = {
      language = "logql";
      rules.IdrLivekitIngressSessionFailed = {
        expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${source}} |~ "ingress failed|pipeline failure" [10m])) > 0'';
        annotations.summary = lib.mkDefault "LiveKit Ingress ${instance} reported a failed session.";
      };
    };
    dashboards.livekit-ingress = {
      file = builtins.toFile "livekit-ingress-dashboard.json" (builtins.toJSON (import ./dashboard.nix {inherit lib withMesh;}));
      sourceVariable = "source";
      folder = lib.mkDefault "LiveKit";
      inputs.metrics.signal = "metrics";
      inputs.mesh = lib.mkIf withMesh {
        source = "idr-mesh";
        signal = "metrics";
        optional = true;
      };
      inputs.logs = {
        signal = "logs";
        optional = true;
      };
    };
  };
}
