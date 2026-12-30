{tls}: {
  config,
  lib,
  ...
}: let
  inherit (config.idr.grafana-image-renderer) port;
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="renderer"'';
  label = "Grafana Image Renderer {{ $labels.source }} on {{ $labels.machine }}";
  requests = ''http_request_duration_count{${own},path=~"GET /render(/csv)?"}'';
  alerts = {
    IdrGrafanaRendererUnavailable = {
      expr = "up{${own}} == 0";
      for = "3m";
      annotations.summary = "The collector cannot reach ${label}.";
    };
    IdrGrafanaRendererFailed = {
      expr = ''sum by (machine, source) (increase(http_request_duration_count{${own},path=~"GET /render(/csv)?",status_code=~"401|408|429|5.."}[10m])) >= 3'';
      annotations.summary = "${label} repeatedly refused or failed to render requests.";
    };
    IdrGrafanaRendererSlow = {
      expr = ''sum by (machine, source) (increase(http_request_duration_sum{${own},path=~"GET /render(/csv)?"}[10m])) / sum by (machine, source) (increase(${requests}[10m])) > 30'';
      for = "5m";
      annotations.summary = "${label} takes more than 30 seconds on average to render.";
    };
    IdrGrafanaRendererMemory = {
      expr = ''process_peak_memory_avg{${own}} > 2147483648'';
      for = "10m";
      annotations.summary = "Browser processes on ${label} peak above 2 GiB on average.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry = {
    metrics.renderer = {
      format = "prometheus";
      tcp = {
        inherit port;
        address = "::1";
        tls = lib.mkIf tls {
          serverName = lib.mkDefault (
            if config.idr.mesh.enable
            then "${config.idr.mesh.id}.mesh"
            else "localhost"
          );
        };
      };
    };
    alerts.idr-grafana-image-renderer.rules = lib.mkIf config.idr.telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) alerts);
  };
}
