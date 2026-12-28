{
  lib,
  withMesh,
}: let
  api = ''source="$source",endpoint="livekit"'';
  files = ''source="$source",endpoint="files"'';
  mesh = ''source="idr-mesh",workload="$source"'';
  query = legendFormat: expr: {inherit legendFormat expr;};
  chart = input: title: unit: queries: {
    inherit input title unit queries;
  };
  server = chart "metrics";
  readiness = [
    (chart "mesh" "Ready for new work" "short" [
      (query "{{machine}}" "idr_mesh_workload_ready{${mesh}}")
    ])
    (chart "mesh" "Rolling restart" "short" [
      (query "{{machine}} {{phase}}" "idr_mesh_roll_phase{${mesh}}")
    ])
  ];
  panels = [
    (server "Current rooms and participants" "short" [
      (query "{{machine}} rooms" "livekit_room_total{${api}}")
      (query "{{machine}} participants" "livekit_participant_total{${api}}")
    ])
    (server "Current tracks" "short" [
      (query "{{machine}} {{kind}} published" "livekit_track_published_total{${api}}")
      (query "{{machine}} {{kind}} subscribed" "livekit_track_subscribed_total{${api}}")
    ])
    (server "Media traffic" "Bps" [
      (query "{{machine}} {{direction}}" "sum by (machine, direction) (rate(livekit_packet_bytes{${api}}[$__rate_interval]))")
    ])
    (server "Packets and retransmissions" "pps" [
      (query "{{machine}} {{direction}} {{transmission}}" "sum by (machine, direction, transmission) (rate(livekit_packet_total{${api}}[$__rate_interval]))")
    ])
    (server "Mean packet loss per stream sample" "percent" [
      (query "{{machine}} {{direction}}" "sum by (machine, direction) (rate(livekit_packet_loss_percent_sum{${api}}[$__rate_interval])) / sum by (machine, direction) (rate(livekit_packet_loss_percent_count{${api}}[$__rate_interval]))")
    ])
    (server "Connection quality score, 10th percentile" "short" [
      (query "{{machine}}" "histogram_quantile(0.1, sum by (machine, le) (rate(livekit_quality_score_bucket{${api}}[$__rate_interval])))")
    ])
    (server "API requests" "reqps" [
      (query "{{machine}} {{status}}" "sum by (machine, status) (rate(livekit_node_twirp_request_status{${api}}[$__rate_interval]))")
    ])
    (server "API latency, 95th percentile" "ms" [
      (query "{{service}}.{{method}}" "histogram_quantile(0.95, sum by (service, method, le) (rate(livekit_node_twirp_request_latency_ms_bucket{${api}}[$__rate_interval])))")
    ])
    (server "Participant connections" "ops" [
      (query "{{machine}} {{state}}" "sum by (machine, state) (rate(livekit_participant_join_total{${api}}[$__rate_interval]))")
    ])
    (server "Webhook deliveries" "ops" [
      (query "{{machine}} {{status}} {{reason}}" "sum by (machine, status, reason) (rate(livekit_webhook_dispatch_total{${api}}[$__rate_interval]))")
    ])
    (server "CPU cores" "short" [
      (query "{{machine}} used" "rate(process_cpu_seconds_total{${api}}[$__rate_interval])")
      (query "{{machine}} Go concurrency" "go_sched_gomaxprocs_threads{${api}}")
    ])
    (server "Resident memory" "bytes" [
      (query "{{machine}}" "process_resident_memory_bytes{${api}}")
    ])
  ];
  rotation = [
    (server "Time waiting for key activation" "s" [
      (query "{{machine}} {{client}}" "time() - idr_livekit_rotation_started_timestamp_seconds{${files}} and idr_livekit_rotation_pending{${files}} == 1")
    ])
    (server "Estimated key overlap left during activation" "s" [
      (query "{{machine}} {{client}}" "idr_livekit_rotation_started_timestamp_seconds{${files}} + idr_livekit_rotation_retention_seconds{${files}} - time() and idr_livekit_rotation_pending{${files}} == 1")
    ])
    (server "Key activation checks" "ops" [
      (query "{{machine}} checks" "rate(idr_livekit_activation_checks_total{${files}}[$__rate_interval])")
      (query "{{machine}} probes" "rate(idr_livekit_activation_probes_total{${files}}[$__rate_interval])")
      (query "{{machine}} failures" "rate(idr_livekit_activation_failures_total{${files}}[$__rate_interval])")
    ])
    (server "Time spent checking keys per second" "s" [
      (query "{{machine}} elapsed" "rate(idr_livekit_activation_seconds_total{${files}}[$__rate_interval])")
      (query "{{machine}} CPU" "rate(idr_livekit_activation_cpu_seconds_total{${files}}[$__rate_interval])")
    ])
  ];
in {
  title = "LiveKit";
  tags = ["idr"];
  editable = false;
  refresh = "1m";
  schemaVersion = 41;
  time = {
    from = "now-6h";
    to = "now";
  };
  panels =
    lib.imap0 (index: panel: let
      datasource = {
        type = "prometheus";
        uid = "$" + panel.input;
      };
    in {
      inherit datasource;
      inherit (panel) title;
      type = "timeseries";
      id = index + 1;
      gridPos = {
        h = 8;
        w = 12;
        x = lib.mod index 2 * 12;
        y = builtins.div index 2 * 8;
      };
      fieldConfig = {
        defaults.unit = panel.unit;
        overrides = [];
      };
      targets = lib.imap0 (position: target:
        target
        // {
          inherit datasource;
          refId = builtins.substring position 1 "ABC";
        })
      panel.queries;
    })
    (lib.optionals withMesh readiness ++ panels ++ lib.optionals withMesh rotation);
}
