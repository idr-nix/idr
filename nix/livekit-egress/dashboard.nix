{
  lib,
  meshEnabled,
}: let
  worker = ''source="$source",endpoint="livekit-egress"'';
  mesh = ''source="idr-mesh",workload="$source"'';
  chart = input: title: unit: legendFormat: expr: {
    inherit input title unit legendFormat expr;
  };
  egress = chart "metrics";
  rates = labels: metric: "sum by (machine${labels}) (rate(livekit_egress_${metric}{${worker}}[$__rate_interval]))";
  latency = labels: metric: "histogram_quantile(0.95, ${rates ", le${labels}" "${metric}_bucket"})";
  panels = [
    (egress "Idle workers" "short" "{{machine}}" "livekit_egress_available{${worker}}")
    (egress "Can accept a web job" "short" "{{machine}}" "livekit_egress_can_accept_request{${worker}}")
    (egress "Active jobs" "short" "{{machine}} {{type}}" "livekit_egress_requests{${worker}}")
    (egress "Handler exits" "ops" "{{machine}} {{type}} {{result}}" (rates ", type, result" "handler_results_total"))
    (egress "StartEgress latency, 95th percentile" "ms" "{{machine}}" ''histogram_quantile(0.95, sum by (machine, le) (rate(livekit_psrpc_request_time_ms_bucket{${worker},method="StartEgress"}[$__rate_interval])))'')
    (egress "StartEgress errors" "ops" "{{machine}} {{error_code}}" ''sum by (machine, error_code) (rate(livekit_psrpc_error_total{${worker},method="StartEgress"}[$__rate_interval]))'')
    (egress "Primary uploads" "ops" "{{machine}} {{type}} {{status}}" (rates ", type, status" "pipeline_uploads"))
    (egress "Backup writes" "ops" "{{machine}} {{output_type}}" (rates ", output_type" "backup_storage_writes"))
    (egress "Upload latency, 95th percentile" "ms" "{{machine}} {{type}} {{status}}" (latency ", type, status" "pipline_upload_response_time_ms"))
    (egress "Finalization, 95th percentile" "s" "{{machine}} {{type}} {{outputs}}" (latency ", type, outputs" "finalization_seconds"))
    (egress "Production stalls" "ops" "{{machine}} {{type}} {{output_kind}}" (rates ", type, output_kind" "production_stalls_total"))
    (egress "Delivery stalls" "ops" "{{machine}} {{type}} {{output_kind}}" (rates ", type, output_kind" "delivery_stalls_total"))
    (egress "Job status update failures" "ops" "{{machine}} {{outcome}}" (rates ", outcome" "io_update_failures_total"))
    (egress "Stream reconnect attempts" "ops" "{{machine}} {{type}}" (rates ", type" "stream_reconnects_total"))
    (egress "Load against configured limits" "percentunit" "{{machine}} {{type}}" "livekit_load_ratio{${worker}}")
    (egress "Machine CPU load" "percentunit" "{{machine}}" "livekit_node_cpu_load{${worker}}")
    (egress "Process resident memory" "bytes" "{{machine}}" "livekit_egress_proc_rss_bytes{${worker}}")
    (egress "Cgroup memory" "bytes" "{{machine}}" "livekit_egress_cgroup_memory_bytes{${worker}} and livekit_egress_cgroup_read_success{${worker}} == 1")
    (egress "Free space on worker filesystems" "bytes" "{{machine}} {{mountpoint}}" ''node_filesystem_avail_bytes{source="host",endpoint="node",fstype!~"tmpfs|ramfs"} and on (machine) up{${worker}}'')
    (egress "Draining" "short" "{{machine}}" "livekit_egress_is_disabled{${worker}}")
    (egress "Stopping" "short" "{{machine}}" "livekit_egress_is_terminating{${worker}}")
  ];
  meshPanels = [
    (chart "mesh" "Redis connectivity" "short" "{{machine}}" ''idr_mesh_readiness_check_pass{${mesh},check="livekit-egress-redis"}'')
    (chart "mesh" "Ready in the mesh" "short" "{{machine}}" "idr_mesh_workload_ready{${mesh}}")
    (chart "mesh" "Rolling restart" "short" "{{machine}} {{phase}}" "idr_mesh_roll_phase{${mesh}}")
  ];
in {
  title = "LiveKit Egress";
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
      fieldConfig.defaults.unit = panel.unit;
      targets = [
        {
          inherit datasource;
          inherit (panel) expr legendFormat;
          refId = "A";
        }
      ];
    })
    (panels ++ lib.optionals meshEnabled meshPanels);
}
