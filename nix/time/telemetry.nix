{
  lib,
  unit,
  runtime,
  fallback,
}: let
  source = "source=${builtins.toJSON unit}";
  target = "{{ $labels.source }} on {{ $labels.machine }}";
in {
  metrics.time = {
    format = "prometheus";
    file = "${runtime}/time.prom";
  };
  alerts.idr-time.rules = lib.mapAttrsRecursive (_: lib.mkDefault) ({
      IdrTimeNoSource = {
        expr = "idr_time_synchronised{${source}} == 0";
        for = "5m";
        annotations.summary = "${target} has no selected time source.";
      };
      IdrTimeOffset = {
        expr = "abs(idr_time_offset_seconds{${source}}) > 0.05";
        for = "5m";
        annotations.summary = "${target} measures over 50 ms of clock error.";
      };
      IdrTimeSourcesSlow = {
        expr = "max_over_time(idr_time_reconcile_seconds{${source}}[5m]) > 2 or rate(idr_time_controller_cpu_seconds_total{${source}}[5m]) > 0.1";
        annotations.summary = "Following the time sources of ${target} takes over two seconds or over 10% of one CPU.";
      };
      IdrTimeMetricsStale = {
        expr = ''time() - node_textfile_mtime_seconds{${source}} > 120 or up{${source},endpoint="files"} unless on (machine, source) idr_time_synchronised{${source}}'';
        for = "5m";
        annotations.summary = "Time measurements for ${target} are stale or missing.";
      };
    }
    // lib.optionalAttrs fallback {
      IdrTimeUsingUplink = {
        expr = ''idr_time_selected{${source},tier="uplink"} == 1'';
        for = "1h";
        annotations.summary = "${target} has relied on fallback time for an hour.";
      };
    });
}
