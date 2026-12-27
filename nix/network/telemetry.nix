{
  pkg,
  proxyNames,
}: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  dir = "/run/idr-network-metrics";
  file = "${dir}/network.prom";
  window = toString (lib.max 300 (2 * config.idr.network.reconcileSeconds + 60));
  traceEnvironment.IDR_NETWORK_OTLP_HTTP = "http://${config.idr.telemetry.sources.idr-networkd.otlp.http}/v1/traces";
  rules = {
    IdrNetworkNotConverged = {
      expr = ''idr_network_converged{source="network"} == 0'';
      for = "5m";
      annotations.summary = "IDR cannot apply the network configuration on {{ $labels.machine }}.";
    };
    IdrNetworkStalled = {
      expr = ''changes(idr_network_reconciliations_total{source="network"}[${window}s]) == 0'';
      for = "5m";
      annotations.summary = "IDR stopped checking network resources on {{ $labels.machine }}.";
    };
    IdrNetworkBusy = {
      expr = ''rate(idr_network_reconcile_busy_seconds_total{source="network"}[5m]) > 0.65'';
      for = "5m";
      annotations.summary = "Network reconciliation occupied over 65% of the last five minutes on {{ $labels.machine }}. Check scan triggers and phase timings.";
    };
    IdrNetworkHighCPU = {
      expr = ''rate(idr_network_cpu_seconds_total{source="network"}[5m]) > 0.5'';
      for = "5m";
      annotations.summary = "Network reconciliation and its helpers used over half a CPU core on {{ $labels.machine }}.";
    };
    IdrNetworkSlowScan = {
      expr = ''time() - idr_network_last_slow_reconcile_timestamp_seconds{source="network"} < 300'';
      annotations.summary = "A network scan took at least 10 seconds on {{ $labels.machine }}. Inspect network.reconcile traces.";
    };
    IdrNetworkMTUErrors = {
      expr = ''idr_network_wireguard_mtu_errors{source="network"} > 0'';
      for = "5m";
      annotations.summary = "WireGuard MTU or endpoint adjustment is failing on {{ $labels.machine }}. Check observed.wireguardMTUErrors in idr-network status.";
    };
    IdrNetworkSlowMTUProbes = {
      expr = ''rate(idr_network_wireguard_mtu_answered_seconds_total{source="network"}[5m]) > 30 * rate(idr_network_wireguard_mtu_answered_rounds_total{source="network"}[5m])'';
      for = "5m";
      annotations.summary = "Answered WireGuard MTU probe rounds on {{ $labels.machine }} average over 30 seconds including queue time.";
    };
    IdrNetworkSlowSwitch = {
      expr = ''(idr_network_last_wait_seconds{source="network"} > 10 or idr_network_last_wait_success{source="network"} == 0) and (time() - idr_network_last_wait_timestamp_seconds{source="network"} < 600)'';
      annotations.summary = "Network {{ $labels.action }} failed or waited over 10 seconds on {{ $labels.machine }}.";
    };
  };
in {
  config = lib.mkIf config.idr.network.enable (lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) {
      # The network journal spans several namespaces. The daemon pushes
      # from root and must not wait for the collector's namespace at boot.
      idr.telemetry.sources.idr-networkd = lib.mkIf config.idr.telemetry.collecting {traces.reconcile = {};};
      idr.telemetry.sources.network = {
        units =
          ["idr-network-dns.service" "idr-network-dns-zones.service" "idr-network-resolv@.service" "idr-network-metrics.service" "idr-network-metrics.timer"]
          ++ lib.concatMap (unit: ["${unit}.socket" "${unit}.service"]) (lib.unique proxyNames);
        metrics.namespaces = {
          format = "prometheus";
          inherit file;
        };
        alerts.idr-network.rules = lib.mapAttrsRecursive (_: lib.mkDefault) rules;
        dashboards.namespaces = {
          file = ./dashboard.json;
          folder = lib.mkDefault "Network";
          inputs.metrics.signal = "metrics";
        };
      };
    })
    (lib.mkIf (config.idr.telemetry.collecting or false) {
      systemd.services =
        lib.genAttrs ["idr-networkd" "idr-network-prepare" "idr-network-commit"] (_: {
          environment = traceEnvironment;
        })
        // {
          idr-network-metrics = {
            path = [pkgs.curl];
            environment = traceEnvironment;
            description = "Record IDR network metrics";
            after = ["idr-networkd.service"];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${lib.getExe pkg} metrics ${file}";
              RuntimeDirectory = "idr-network-metrics";
              RuntimeDirectoryPreserve = true;
              CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_DAC_READ_SEARCH"];
              NoNewPrivileges = true;
            };
          };
        };
      systemd.timers.idr-network-metrics = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnActiveSec = "1s";
          OnUnitActiveSec = "30s";
          AccuracySec = "1s";
        };
      };
    })
  ]);
}
