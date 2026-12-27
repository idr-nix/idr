# The daemon writes its own metrics and pushes traces of changes, both only
# while the machine collects.
top: {
  config,
  lib,
  options,
  ...
}: let
  metrics = "/run/idr-connectivity/metrics.prom";
  proxy = "idr-connectivity-otlp";
  socket = "/run/${proxy}.sock";
  # Not the proxy's name, which its dynamic user takes.
  group = "idr-connectivity-traces";
  own = metric: ''idr_connectivity_${metric}{source="idr-connectivity"}'';
  selected = metric: labels: ''idr_connectivity_${metric}{source="idr-connectivity", ${labels}}'';
  modified = ''node_textfile_mtime_seconds{source="idr-connectivity"}'';
  dhtRules = lib.optionalAttrs config.idr.connectivity.dht.enable {
    IdrConnectivityDhtUnavailable = let
      attempts = outcome: ''increase(${selected "operations_total" ''operation=~"dht_publish|dht_lookup",outcome="${outcome}"''}[5m]) > 0'';
    in {
      expr = ''${attempts "failure"} unless on (machine, operation) ${attempts "success"}'';
      for = "5m";
      annotations.summary = "Connectivity {{ $labels.operation }} on {{ $labels.machine }} keeps failing. Check bootstrap nodes and UDP connectivity.";
    };
  };
  rules = {
    IdrConnectivityReconciliationPending = {
      expr = "${own "reconciliation_pending"} > 0";
      for = "1m";
      annotations.summary = "Connectivity on {{ $labels.machine }} could not finish applying paths for a minute. Check idr-connectivity status and idr-network status.";
    };
    IdrConnectivityAddressConflict = {
      expr = ''${own "address_conflict"} > 0'';
      annotations.summary = "A peer on {{ $labels.machine }} was refused because its transport address is already in use. Check idr-connectivity status.";
    };
    IdrConnectivityPathLost = {
      expr = "${own "longest_outage_seconds"} > 300";
      annotations.summary = "{{ $labels.machine }} has had no path to a machine that it needs for over five minutes. Compare failed attempts by reason.";
    };
    IdrConnectivitySlowRecovery = {
      expr = let
        recovery = metric: selected "path_wait_seconds_${metric}" ''kind="recovery"'';
      in ''
        histogram_quantile(0.95, rate(${recovery "bucket"}[15m])) > 30
        and on (machine) increase(${recovery "count"}[15m]) >= 3
      '';
      annotations.summary = "Connectivity on {{ $labels.machine }} has had repeated outages with slow recovery. Run idr-connectivity diagnose and compare recovery actions.";
    };
    IdrConnectivityUnstable = {
      expr = "${own "unstable_peers"} > 0";
      annotations.summary = "Paths of {{ $value }} machines changed or returned at least four times in ten minutes on {{ $labels.machine }}.";
    };
    IdrConnectivityQueueDelay = {
      expr = "histogram_quantile(0.95, rate(${own "queue_delay_seconds_bucket"}[5m])) > 0.1 or ${own "oldest_packet_seconds"} > 0.1";
      for = "5m";
      annotations.summary = "One in twenty packets waits over 100 ms in the send queue of {{ $labels.machine }}.";
    };
    # A queue that nothing leaves measures no delay.
    IdrConnectivityQueueStuck = {
      expr = "min_over_time(${own "queue_packets"}[2m]) > 0 unless rate(${own "queue_delay_seconds_count"}[2m]) > 0";
      for = "2m";
      annotations.summary = "Packets wait in the send queue of {{ $labels.machine }} and none leaves.";
    };
    # Not what strangers send to forbidden ports, nor what a lost path
    # drops, which has its own alert.
    IdrConnectivityDrops = {
      expr = "sum without (reason) (rate(${selected "drops_total" ''reason!~"forbidden|no_path"''}[5m])) > 1";
      for = "5m";
      annotations.summary = "{{ $labels.machine }} has dropped over one packet a second between machines for five minutes.";
    };
    IdrConnectivityHighCPU = {
      expr = "rate(${own "cpu_seconds_total"}[5m]) > 0.5";
      for = "10m";
      annotations.summary = "Connectivity has used over half a CPU core on {{ $labels.machine }} for ten minutes. Compare its traffic, notifications and operations.";
    };
    # The highest bucket that gained an observation.
    IdrConnectivitySlowOperation = {
      expr = "histogram_quantile(1, rate(${own "operation_seconds_bucket"}[10m])) > 30";
      annotations.summary = "The operation {{ $labels.operation }} took over 30 seconds on {{ $labels.machine }}. Inspect its connectivity.{{ $labels.operation }} trace.";
    };
    IdrConnectivityStuckOperation = {
      expr = "${own "oldest_operation_seconds"} > 120";
      for = "1m";
      annotations.summary = "A connectivity operation has not finished for over two minutes on {{ $labels.machine }}.";
    };
    IdrConnectivityMetricsStale = {
      expr = ''time() - ${modified} > 120 or up{source="idr-connectivity", endpoint="files"} unless on (machine) ${modified}'';
      for = "5m";
      annotations.summary = "Connectivity measurements of {{ $labels.machine }} are stale or missing.";
    };
  };
in {
  config = lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf config.idr.connectivity.enable (lib.mkMerge [
    {
      # A source of its own, without units, whose endpoint is in root. With
      # the daemon's unit, its socket would wait for the collector's
      # namespace and the daemon for the socket, while the mesh, which makes
      # that namespace, can need the daemon.
      idr.telemetry.sources.idr-connectivity-traces = lib.mkIf config.idr.telemetry.collecting {traces.changes = {};};
      idr.telemetry.sources.idr-connectivity = {
        units = ["idr-connectivity.service"] ++ lib.optionals config.idr.telemetry.collecting ["${proxy}.socket" "${proxy}.service"];
        metrics.connectivity = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-connectivity.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (rules // dhtRules);
        dashboards.connectivity = {
          file = ./dashboard.json;
          folder = lib.mkDefault "Network";
          inputs.metrics.signal = "metrics";
        };
      };
    }
    (lib.mkIf config.idr.telemetry.collecting (let
      # A Unix socket leads out of physical, where the daemon runs, without
      # the right to enter other namespaces.
      forward = top.idr-lib.mkSocketProxy {
        unit = proxy;
        description = "Traces of IDR connectivity to the collector";
        listen = [socket];
        command = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd --exit-idle-time=90s ${config.idr.telemetry.sources.idr-connectivity-traces.otlp.http}";
        socket = {
          wantedBy = ["sockets.target"];
          socketConfig = {
            SocketGroup = group;
            SocketMode = "0660";
            RemoveOnStop = true;
          };
        };
        serviceConfig = {
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
        };
      };
    in {
      idr.privateGroups = [
        {
          name = group;
          owner = "traces of idr-connectivity";
        }
      ];
      systemd.sockets.${proxy} = forward.socket;
      systemd.services = {
        ${proxy} = forward.service;
        idr-connectivity = {
          environment = {
            IDR_CONNECTIVITY_METRICS = metrics;
            IDR_CONNECTIVITY_OTLP_SOCKET = socket;
          };
          serviceConfig.SupplementaryGroups = [group];
        };
      };
    }))
  ]));
}
