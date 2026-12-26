{
  lib,
  mesh,
  sendRoute,
  busy,
}: let
  own = ''source="$source"'';
  chart = title: unit: legendFormat: expr: {
    inherit title unit legendFormat expr;
  };
  rate = labels: metric: "sum by (machine, ${labels}) (rate(${metric}[$__rate_interval]))";
  panels =
    lib.optionals mesh [
      ((chart "Active homeserver" "short" "{{machine}}" ''idr_mesh_workload_active{source="idr-mesh",workload="$source"}'') // {input = "mesh";})
      ((chart "Ready for traffic" "short" "{{machine}}" ''idr_mesh_workload_ready{source="idr-mesh",workload="$source"}'') // {input = "mesh";})
    ]
    ++ [
      (chart "Client API responses" "reqps" "{{machine}} HTTP {{http_response_status_code}}"
        (rate "http_response_status_code" ''http_server_request_duration_seconds_count{${own},http_route=~"/_matrix/client/.*",http_route!="/_matrix/client/versions"}''))
      (chart "Room event send latency, 95th percentile" "s" "{{machine}}" (let
        requests = rate "le" "http_server_request_duration_seconds_bucket{${own},${sendRoute}}";
      in "histogram_quantile(0.95, ${requests})"))
      (chart "Messages waiting for senders" "short" "{{machine}}" "continuwuity_sender_queue_depth{${own}}")
      (chart "Estimated outgoing requests" "short" "{{machine}} {{state}}" "continuwuity_sender_requests{${own}}")
      (chart "Outgoing transactions" "ops" "{{machine}} {{destination}} {{outcome}}"
        (rate "destination, outcome" "continuwuity_sender_transaction_duration_seconds_count{${own}}"))
      (chart "Outgoing transaction latency, 95th percentile" "s" "{{machine}} {{destination}}" (let
        transactions = rate "destination, le" "continuwuity_sender_transaction_duration_seconds_bucket{${own}}";
      in "histogram_quantile(0.95, ${transactions})"))
      (chart "Incoming federated room events" "ops" "{{machine}} {{outcome}}"
        (rate "outcome" "continuwuity_federation_incoming_pdus_total{${own}}"))
      (chart "Federation destinations in backoff or with stale addresses" "short" "{{machine}} {{state}}" "continuwuity_federation_destinations{${own}}")
      (chart "RocksDB table files" "bytes" "{{machine}}" "continuwuity_database_size_bytes{${own}}")
      (chart "Estimated stored media files" "short" "{{machine}}" "continuwuity_media_files{${own}}")
      (chart "Runtime worker utilization" "percentunit" "{{machine}}" (busy own "$__rate_interval"))
      (chart "Tasks waiting for runtime workers" "short" "{{machine}}" "continuwuity_tokio_global_queue_depth{${own}}")
      (chart "CPU cores" "short" "{{machine}} {{cpu_mode}}" "rate(process_cpu_time_seconds_total{${own}}[$__rate_interval])")
      (chart "Resident memory" "bytes" "{{machine}}" "process_memory_usage_bytes{${own}}")
    ];
in {
  title = "Continuwuity";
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
        uid = "$" + (panel.input or "metrics");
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
