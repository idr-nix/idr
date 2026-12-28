{
  lib,
  withMesh,
}: let
  sip = ''source="$source",endpoint="livekit-sip"'';
  mesh = ''source="idr-mesh",workload="$source"'';
  chart = input: title: unit: legendFormat: expr: {
    inherit input title unit legendFormat expr;
  };
  bridge = chart "metrics";
  rates = labels: metric: "sum by (machine, dir${labels}) (rate(livekit_sip_${metric}{${sip}}[$__rate_interval]))";
  latency = labels: metric: "histogram_quantile(0.95, ${rates ", le${labels}" "${metric}_bucket"})";
  panels =
    [
      (bridge "Accepting calls" "short" "{{machine}}" "livekit_sip_available{${sip}}")
      (bridge "Active calls" "short" "{{machine}} {{dir}}" "sum by (machine, dir) (livekit_sip_calls_active{${sip}})")
      (bridge "Accepted invitations" "ops" "{{machine}} {{dir}}" (rates "" "invite_accepted"))
      (bridge "Rejected invitations" "ops" "{{machine}} {{dir}} {{reason}}" (rates ", reason" "invite_error"))
      (bridge "Call terminations" "ops" "{{machine}} {{dir}} {{result}} {{reason}}" (rates ", result, reason" "calls_terminated"))
      (bridge "RTP packets" "pps" "{{machine}} {{dir}} {{op}}" (rates ", op" "packets_rtp"))
      (bridge "Inbound call setup, 95th percentile" "s" "{{machine}} {{outcome}}" (latency ", outcome" "dur_setup_sec"))
      (bridge "Call duration, 95th percentile" "s" "{{machine}} {{dir}}" (latency "" "dur_call_sec"))
      (bridge "Inbound room join, 95th percentile" "s" "{{machine}}" ''histogram_quantile(0.95, sum by (machine, le) (rate(livekit_sip_stage_dur_sec_bucket{${sip},stage="join-room"}[$__rate_interval])))'')
      (bridge "Outbound time to answer, 95th percentile" "s" "{{machine}}" ''histogram_quantile(0.95, sum by (machine, le) (rate(livekit_sip_dur_join_sec_bucket{${sip},dir="out"}[$__rate_interval])))'')
      (bridge "Bridge CPU cores" "short" "{{machine}}" "rate(process_cpu_seconds_total{${sip}}[$__rate_interval])")
      (bridge "Resident memory" "bytes" "{{machine}}" "process_resident_memory_bytes{${sip}}")
      (bridge "Machine CPU load" "percentunit" "{{machine}}" "livekit_node_cpu_load{${sip}}")
    ]
    ++ lib.optionals withMesh [
      (chart "mesh" "Redis connectivity" "short" "{{machine}}" ''idr_mesh_readiness_check_pass{${mesh},check="livekit-sip-redis"}'')
      (chart "mesh" "Ready in the mesh" "short" "{{machine}}" "idr_mesh_workload_ready{${mesh}}")
      (chart "mesh" "Rolling restart" "short" "{{machine}} {{phase}}" "idr_mesh_roll_phase{${mesh}}")
    ];
in {
  title = "LiveKit SIP";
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
    panels;
}
