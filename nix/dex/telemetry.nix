{
  config,
  lib,
  ...
}: let
  unit = builtins.toJSON config.systemd.unitName;
  own = ''source=${unit},endpoint="dex"'';
  server = "Dex {{ $labels.source }} on {{ $labels.machine }}";
  logged = pattern: ''sum by (machine, source) (count_over_time({source=${unit},job="journal"} |~ "${pattern}" [5m]))'';
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry = lib.mkIf config.idr.telemetry.collecting {
    metrics.dex = {
      format = "prometheus";
      tcp = {
        address = "::1";
        port = config.idr.dex.telemetryPort;
      };
    };
    alerts.idr-dex.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrDexHttpErrors = {
        expr = ''sum by (machine, source) (increase(http_requests_total{${own},code=~"5.."}[5m])) >= 5'';
        annotations.summary = "${server} returned at least five HTTP server errors in five minutes. Check its storage and sign-in providers.";
      };
      IdrDexSlow = {
        expr = "sum by (machine, source) (increase(request_duration_seconds_sum{${own}}[5m])) > 3 * sum by (machine, source) (increase(request_duration_seconds_count{${own}}[5m]))";
        for = "5m";
        annotations.summary = "${server} takes over three seconds on average to answer a request. Check its storage and sign-in providers.";
      };
      IdrDexCpuBusy = {
        expr = "rate(process_cpu_seconds_total{${own}}[5m]) > 0.9 * go_sched_gomaxprocs_threads{${own}}";
        for = "10m";
        annotations.summary = "${server} is using over 90% of its Go CPU budget.";
      };
    };
    alerts.idr-dex-logs = {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrDexConnectorUnavailable = {
          expr = ''${logged "[Ff]ailed to open (all )?connector"} > 0'';
          annotations.summary = "${server} cannot open a sign-in connector. Its journal names the connector and the reason.";
        };
        # A replica that loses the race for one rotation logs a single failure.
        IdrDexKeyRotationFailed = {
          expr = ''${logged "failed to rotate keys"} >= 3'';
          annotations.summary = "${server} repeatedly failed to rotate its signing keys.";
        };
      };
    };
  };
}
