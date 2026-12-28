{
  lib,
  withMesh,
}: let
  worker = ''source="$source",endpoint="livekit-ingress"'';
  mesh = ''source="idr-mesh",workload="$source"'';
  chart = input: title: unit: legendFormat: expr: {
    inherit input title unit legendFormat expr;
  };
  ingress = chart "metrics";
  rate = labels: metric: "sum by (machine, ${labels}) (rate(livekit_ingress_${metric}{${worker}}[$__rate_interval]))";
  percentile = labels: metric: "histogram_quantile(0.95, ${rate "le, ${labels}" "${metric}_bucket"})";
  panels =
    [
      (ingress "Active streams" "short" "{{machine}} {{type}} transcoding={{transcoding}}" "livekit_ingress_requests{${worker}}")
      (ingress "Capacity for the highest-cost request" "short" "{{machine}}" "livekit_ingress_available{${worker}}")
      (ingress "RTMP and WHIP publish attempts" "ops" "{{machine}} {{type}} {{status}}" (rate "type, status" "publish_status"))
      (chart "logs" "Session failure reports over ten minutes" "short" "{{machine}}" ''sum by (machine) (count_over_time({source="$source"} |~ "ingress failed|pipeline failure" [10m]))'')
      (ingress "Pipeline packet latency, 95th percentile" "s" "{{machine}} {{ingress_type}} {{track}}" (percentile "ingress_type, track" "packet_latency_seconds"))
      (ingress "Sessions ending with a handler" "ops" "{{machine}} {{type}} {{media}}" (rate "type, media" "session_avg_cpu_cores_count"))
      (ingress "Mean handler CPU cores per session, 95th percentile" "short" "{{machine}} {{type}} {{media}}" (percentile "type, media" "session_avg_cpu_cores"))
      (ingress "Peak handler CPU cores per session, 95th percentile" "short" "{{machine}} {{type}} {{media}}" (percentile "type, media" "session_max_cpu_cores"))
      (ingress "Controller CPU cores" "short" "{{machine}}" "rate(process_cpu_seconds_total{${worker}}[$__rate_interval])")
      (ingress "Controller resident memory" "bytes" "{{machine}}" "process_resident_memory_bytes{${worker}}")
      (ingress "Machine CPU load" "percentunit" "{{machine}}" "livekit_node_cpu_load{${worker}}")
    ]
    ++ lib.optionals withMesh [
      (chart "mesh" "Redis connectivity" "short" "{{machine}}" ''idr_mesh_readiness_check_pass{${mesh},check="livekit-ingress-redis"}'')
      (chart "mesh" "Ready in the mesh" "short" "{{machine}}" "idr_mesh_workload_ready{${mesh}}")
      (chart "mesh" "Rolling restart" "short" "{{machine}} {{phase}}" "idr_mesh_roll_phase{${mesh}}")
    ];
in {
  title = "LiveKit Ingress";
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
        type =
          if panel.input == "logs"
          then "loki"
          else "prometheus";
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
    panels;
}
