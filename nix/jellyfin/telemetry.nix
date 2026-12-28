_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) jellyfin telemetry;
  scrape = telemetry.collecting && (jellyfin.settings.system.EnableMetrics or false) == true;
  unit = builtins.toJSON config.systemd.unitName;
  own = ''source=${unit},endpoint="jellyfin"'';
  server = "Jellyfin {{ $labels.source }} on {{ $labels.machine }}";
  # Streams, downloads and long polls last as long as their clients want.
  # Only requests that browse the library have a meaningful latency.
  browsing = ''${own},method="GET",controller=~"Items|Movies|Search|Suggestions|TvShows|UserLibrary|UserViews"'';
  requests = "sum by (machine, source) (increase(http_request_duration_seconds_count{${browsing}}[10m]))";
  fast = ''sum by (machine, source) (increase(http_request_duration_seconds_bucket{${browsing},le="2.048"}[10m]))'';
  rules = {
    IdrJellyfinHttpErrors = {
      expr = ''sum by (machine, source) (increase(http_requests_received_total{${own},code=~"5.."}[5m])) >= 5'';
      annotations.summary = "${server} returned at least five HTTP server errors in five minutes.";
    };
    IdrJellyfinHttpSlow = {
      expr = "(${requests} - ${fast}) >= 5 and (${requests} - ${fast}) > 0.1 * ${requests}";
      for = "5m";
      annotations.summary = "Over a tenth of the library requests to ${server} take more than two seconds.";
    };
    # Excludes FFmpeg, whose transcoding may use every CPU by design.
    IdrJellyfinCpuBusy = {
      expr = "rate(process_cpu_seconds_total{${own}}[5m]) > on (machine, source) 0.9 * process_cpu_count{${own}}";
      for = "30m";
      annotations.summary = "The server process of ${server} has used over 90% of its CPUs for 30 minutes, not counting FFmpeg.";
    };
  };
  active = lib.mapAttrs (_: rule:
    rule
    // {
      expr = ''(${rule.expr}) unless on (machine) idr_mesh_workload_active{source="idr-mesh",workload=${unit}} == 0'';
    })
  rules;
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr = {
    # Explicitly false without a collector, as Jellyfin's state may keep an
    # earlier value.
    jellyfin.settings.system.EnableMetrics = lib.mkDefault telemetry.collecting;
    telemetry = lib.mkIf telemetry.collecting {
      metrics.jellyfin = lib.mkIf scrape {
        format = "prometheus";
        tcp = {
          inherit (jellyfin) port;
          address = "127.0.0.1";
          path = "${jellyfin.runtime.basePath}/metrics";
        };
      };
      alerts.idr-jellyfin.rules = lib.mkIf scrape (lib.mapAttrsRecursive (_: lib.mkDefault)
        (
          if config.idr.mesh.singleton.enable
          then active
          else rules
        ));
      alerts.idr-jellyfin-logs = {
        language = "logql";
        rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrJellyfinTranscodingErrors = {
            # FFmpeg exits with 255 or 128 plus the signal when it is stopped,
            # as when a viewer seeks or leaves.
            expr = ''sum by (machine, source) (count_over_time({source=${unit},job="journal"} |~ "FFmpeg exited with code -?[1-9]" !~ "FFmpeg exited with code (130|137|143|255)([^0-9]|$)" [15m])) >= 3'';
            annotations.summary = "FFmpeg failed at least three times in 15 minutes for ${server}. Check the transcoding logs, hardware acceleration and free disk space.";
          };
        };
      };
    };
  };
}
