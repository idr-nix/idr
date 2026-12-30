_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) telemetry;
  inherit (config.idr.imgproxy) settings port;
  bind = settings.IMGPROXY_PROMETHEUS_BIND or null;
  enabled = bind != null && bind != "";
  listener =
    if lib.isString bind
    then builtins.match "(127[.]0[.]0[.]1|[[]::1[]]):([0-9]{1,5})" bind
    else null;
  metricsPort =
    if listener == null
    then 0
    else lib.toIntBase10 (lib.last listener);
  ns = settings.IMGPROXY_PROMETHEUS_NAMESPACE or "";
  prefix = lib.optionalString (ns != null && ns != "") "${ns}_";
  own = ''source=${builtins.toJSON config.systemd.unitName},endpoint="imgproxy"'';
  server = "imgproxy {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = {
    idr.imgproxy.settings = {
      IMGPROXY_PROMETHEUS_BIND = lib.mkIf telemetry.collecting (lib.mkDefault "127.0.0.1:8081");
      IMGPROXY_PROMETHEUS_NAMESPACE = lib.mkDefault "imgproxy";
    };
    systemd.service.serviceConfig.AmbientCapabilities =
      lib.optional (enabled && metricsPort < 1024 && (port >= 1024 || settings.IMGPROXY_NETWORK or "tcp" == "unix")) "CAP_NET_BIND_SERVICE";
    assertions = lib.optional enabled {
      assertion =
        metricsPort
        > 0
        && metricsPort <= 65535
        && metricsPort != port
        && (ns == null || (lib.isString ns && (ns == "" || builtins.match "[a-zA-Z_][a-zA-Z0-9_]*" ns != null)));
      message = "Give imgproxy's Prometheus endpoint a distinct loopback port on 127.0.0.1 or [::1] and a valid metric namespace.";
    };
    idr.telemetry = lib.mkIf (enabled && telemetry.collecting && listener != null) {
      metrics.imgproxy = {
        format = "prometheus";
        tcp = {
          port = metricsPort;
          address =
            if lib.head listener == "[::1]"
            then "::1"
            else "127.0.0.1";
        };
      };
      alerts.idr-imgproxy.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrImgproxyErrors = {
          expr = ''sum by (machine, source) (increase(${prefix}status_codes_total{${own},status=~"5.."}[5m])) >= 5'';
          annotations.summary = "${server} returned at least five server errors in five minutes.";
        };
        IdrImgproxySlow = {
          expr = ''histogram_quantile(0.95, rate(${prefix}request_duration_seconds_bucket{${own}}[5m])) > 2'';
          for = "5m";
          annotations.summary = "The 95th percentile of ${server} request time exceeds two seconds.";
        };
        IdrImgproxyBusy = {
          expr = ''${prefix}workers_utilization{${own}} > 90 or rate(process_cpu_seconds_total{${own}}[5m]) / go_sched_gomaxprocs_threads{${own}} > 0.9'';
          for = "10m";
          annotations.summary = "${server} has over 90% worker or CPU utilization.";
        };
      };
    };
  };
}
