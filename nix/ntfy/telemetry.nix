_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh ntfy telemetry;
  inherit (ntfy) settings;
  unit = config.systemd.unitName;
  enabled = settings.enable-metrics or telemetry.collecting;
  listener = settings.metrics-listen-http;
  parts =
    if lib.isString listener
    then builtins.match "(127[.]0[.]0[.]1|[[]::1[]]):([1-9][0-9]{0,4})" listener
    else null;
  port =
    if parts == null
    then 0
    else lib.toInt (lib.last parts);
  scrape = port > 0 && port <= 65535;

  source = "source=${builtins.toJSON unit}";
  own = ''${source},endpoint="ntfy"'';
  files = ''${source},endpoint="files"'';
  server = "ntfy {{ $labels.source }} on {{ $labels.machine }}";
  success = "increase(ntfy_messages_published_success{${own}}[5m])";
  failure = "increase(ntfy_messages_published_failure{${own}}[5m])";
  native =
    lib.optionalAttrs scrape {
      IdrNtfyPublishFailures = {
        expr = "${failure} >= 5 and ${failure} > 0.01 * (${success} + ${failure})";
        annotations.summary = "${server} failed at least five publishes and over 1% of attempts in five minutes.";
      };
      IdrNtfyPublishSlow = {
        # The upstream gauge records only the last successful publish.
        expr = "ntfy_message_publish_duration_ms{${own}} > 1000 and ${success} >= 5";
        for = "5m";
        annotations.summary = "Publishing to ${server} repeatedly takes over one second.";
      };
      IdrNtfyDatabaseUnavailable = {
        expr = "ntfy_db_up{${own}} == 0";
        for = "2m";
        annotations.summary = "The {{ $labels.role }} database connection at {{ $labels.host }} is unavailable to ${server}.";
      };
      IdrNtfyCpuBusy = {
        expr = "rate(process_cpu_seconds_total{${own}}[5m]) > 0.9 * go_sched_gomaxprocs_threads{${own}}";
        for = "10m";
        annotations.summary = "${server} is using over 90% of its Go CPU budget.";
      };
    }
    // lib.optionalAttrs (scrape && (settings.experimental-cluster-listen or "") != "") {
      IdrNtfyClusterDrops = {
        expr = "increase(ntfy_cluster_queue_dropped_total{${own}}[5m]) > 0";
        annotations.summary = "The cluster queue on ${server} dropped messages.";
      };
    };

  route = "Relay {{ $labels.route }} of ${server}";
  attempts = "increase(idr_ntfy_relay_attempts_total{${files}}[5m])";
  waiting = field: "time() - (idr_ntfy_relay_${field}_since_seconds{${files}} > 0) > 120";
  relays = lib.optionalAttrs (ntfy.relay.routes != {}) {
    IdrNtfyRelayUnavailable = {
      expr = "up{${files}} unless on (machine, source) (time() - idr_ntfy_relay_up_timestamp_seconds{${files}} < 120)";
      for = "1m";
      annotations.summary = "Relay metrics on ${server} are missing or stale.";
    };
    IdrNtfyRelayStalled = {
      expr = "${waiting "disconnected"} or ${waiting "pending"}";
      annotations.summary = "${route} has been disconnected or waiting to deliver a message for over two minutes.";
    };
    IdrNtfyRelayDrops = {
      expr = "increase(idr_ntfy_relay_dropped_total{${files}}[5m]) > 0 or increase(idr_ntfy_relay_refused_total{${files}}[5m]) > 0";
      annotations.summary = "${route} dropped a message or received a permanent rejection.";
    };
    IdrNtfyRelaySlow = {
      expr = "${attempts} >= 3 and increase(idr_ntfy_relay_duration_seconds_total{${files}}[5m]) > 5 * ${attempts}";
      annotations.summary = "${route} took over five seconds per delivery attempt on average.";
    };
    IdrNtfyRelayCpuBusy = {
      expr = "rate(idr_ntfy_relay_cpu_seconds_total{${files}}[5m]) > 0.2";
      for = "5m";
      annotations.summary = "The relay of ${server} is using over a fifth of a CPU.";
    };
  };
  rules = lib.mapAttrs (_: rule:
    rule
    // {
      expr = "(${rule.expr}) unless on (machine) idr_mesh_workload_active{source=\"idr-mesh\",workload=${builtins.toJSON unit}} == 0";
    }) (native // relays);
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = {
    # Without a dedicated listener, enable-metrics exposes /metrics on the public API.
    idr.ntfy.settings.metrics-listen-http = lib.mkDefault (lib.optionalString (enabled == true) "127.0.0.1:9090");
    assertions = [
      {
        assertion = lib.isBool enabled && (scrape || (!enabled && listener == ""));
        message = "Use a dedicated ntfy metrics-listen-http on 127.0.0.1 or [::1] with a valid port on ${unit}.";
      }
    ];
    idr.telemetry = lib.mkIf telemetry.collecting {
      metrics.ntfy = lib.mkIf scrape {
        format = "prometheus";
        tcp = {
          inherit port;
          address =
            if lib.head parts == "[::1]"
            then "::1"
            else "127.0.0.1";
        };
      };
      alerts.idr-ntfy.rules = lib.mkIf (native != {} || relays != {}) (lib.mapAttrsRecursive (_: lib.mkDefault)
        (
          if mesh.singleton.enable
          then rules
          else native // relays
        ));
    };
  };
}
