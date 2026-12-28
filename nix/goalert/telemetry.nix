_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) goalert telemetry;
  listener = goalert.flags.listen-prometheus or null;
  parts =
    if lib.isString listener
    then builtins.match "(127[.]0[.]0[.]1|[[]::1[]]):([1-9][0-9]{0,4})" listener
    else null;
  port =
    if parts == null
    then 0
    else lib.toInt (lib.last parts);
  scrape = port > 0 && port <= 65535;
  unit = builtins.toJSON config.systemd.unitName;
  source = "source=${unit}";
  own = ''${source},endpoint="goalert"'';
  cycle = ''${own},module="Engine"'';
  files = ''${source},endpoint="files"'';
  server = "GoAlert {{ $labels.source }} on {{ $labels.machine }}";
  native = lib.optionalAttrs scrape {
    # API-only instances publish a zero cycle counter but no cycle histogram.
    IdrGoAlertEngineStalled = {
      expr = "increase(goalert_engine_cycle_duration_seconds_count{${cycle}}[3m]) == 0 and on (machine, source) up{${own}} == 1";
      for = "1m";
      annotations.summary = "The engine of ${server} has stopped completing notification cycles.";
    };
    IdrGoAlertEngineSlow = {
      expr = "increase(goalert_engine_cycle_duration_seconds_sum{${cycle}}[5m]) > 5 * increase(goalert_engine_cycle_duration_seconds_count{${cycle}}[5m])";
      for = "5m";
      annotations.summary = "Engine cycles on ${server} take over five seconds on average.";
    };
    IdrGoAlertHttpErrors = {
      expr = ''sum by (machine, source) (increase(goalert_http_server_requests_total{${own},code=~"5.."}[5m])) >= 5'';
      annotations.summary = "${server} returned at least five HTTP server errors in five minutes.";
    };
    # GoAlert counts a webhook as sent even when the provider returns an HTTP error.
    IdrGoAlertOutboundErrors = {
      expr = let
        failed = ''goalert_http_client_requests_duration_seconds_count{${own},method="post",code=~"[45].."}'';
      in ''
        increase(${failed}[5m]) > 0 or
          ((${failed} > 0 unless ${failed} offset 5m) and on (machine, source)
            (up{${own}} offset 5m == 1 or time() - process_start_time_seconds{${own}} < 300))
      '';
      annotations.summary = "An outgoing POST from ${server} received HTTP {{ $labels.code }}. Check notification providers and integrations.";
    };
    IdrGoAlertCpuBusy = {
      expr = "rate(process_cpu_seconds_total{${own}}[5m]) > 0.9 * go_sched_gomaxprocs_threads{${own}}";
      for = "10m";
      annotations.summary = "${server} is using over 90% of its Go CPU budget.";
    };
  };
  provisioning = lib.optionalAttrs (goalert.provision != null) {
    IdrGoAlertProvisionFailed = {
      expr = "idr_goalert_provision_failed{${files}} == 1";
      for = "2m";
      annotations.summary = "${server} cannot apply its declarations.";
    };
    IdrGoAlertProvisionSlow = {
      expr = "idr_goalert_provision_duration_seconds{${files}} > 30 or rate(idr_goalert_provision_cpu_seconds_total{${files}}[15m]) > 0.2";
      annotations.summary = "${server} takes over 30 seconds or a fifth of a CPU to reconcile declarations.";
    };
  };
  rules = native // provisioning;
  active = lib.mapAttrs (_: rule:
    rule
    // {
      expr = ''(${rule.expr}) unless on (machine) idr_mesh_workload_active{source="idr-mesh",workload=${unit}} == 0'';
    })
  rules;
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = {
    idr.goalert.flags = lib.mkIf telemetry.collecting {
      listen-prometheus = lib.mkDefault "[::1]:2112";
    };
    assertions = [
      {
        assertion = listener == null || listener == "" || scrape;
        message = "Use 127.0.0.1:<port> or [::1]:<port> for GoAlert's listen-prometheus on ${config.systemd.unitName}.";
      }
    ];
    idr.telemetry = lib.mkIf telemetry.collecting {
      metrics.goalert = lib.mkIf scrape {
        format = "prometheus";
        tcp = {
          inherit port;
          address =
            if lib.head parts == "[::1]"
            then "::1"
            else "127.0.0.1";
        };
      };
      alerts.idr-goalert.rules = lib.mkIf (rules != {}) (lib.mapAttrsRecursive (_: lib.mkDefault)
        (
          if config.idr.mesh.singleton.enable
          then active
          else rules
        ));
      # Errors calling a provider do not increment goalert_notification_sent_total.
      alerts.idr-goalert-logs = {
        language = "logql";
        rules.IdrGoAlertSendErrors = {
          expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${source}} |~ "send (message|outgoing messages): " [5m])) > 0'';
          annotations.summary = lib.mkDefault "${server} logged an error sending notifications. Check the affected destinations.";
        };
      };
    };
  };
}
