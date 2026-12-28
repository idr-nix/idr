webserver: {
  config,
  lib,
  ...
}: let
  inherit (config.idr.pdns) settings provision;
  # /metrics shares the web server's Basic authentication, independently of the API key.
  scrape = webserver && lib.elem (settings.webserver-password or null) [null ""];
  source = "source=${builtins.toJSON config.systemd.unitName}";
  own = ''${source},endpoint="pdns"'';
  files = ''${source},endpoint="files"'';
  server = "PowerDNS {{ $labels.source }} on {{ $labels.machine }}";
  alerts = lib.optionalAttrs scrape {
    IdrPdnsServerFailures = {
      expr = let
        failures = "increase(pdns_auth_servfail_packets{${own}}[5m])";
      in ''
        ${failures} >= 5 and ${failures} > 0.01 *
          (increase(pdns_auth_udp_queries{${own}}[5m]) + increase(pdns_auth_tcp_queries{${own}}[5m]))
      '';
      annotations.summary = "${server} returned at least five SERVFAILs and failed over 1% of queries in five minutes.";
    };
    IdrPdnsDroppedQueries = {
      expr = "increase(pdns_auth_overload_drops{${own}}[10m]) + increase(pdns_auth_timedout_packets{${own}}[10m]) > 0";
      annotations.summary = "${server} dropped queries due to backend overload or timeout.";
    };
    IdrPdnsSlowQueries = {
      # The latency gauge is updated only when answering UDP queries.
      expr = "pdns_auth_latency{${own}} > 50000 and increase(pdns_auth_udp_answers{${own}}[5m]) > 0";
      for = "5m";
      annotations.summary = "${server} takes over 50 ms on average to answer UDP queries.";
    };
    IdrPdnsTransferBacklog = {
      expr = "pdns_auth_xfr_queue{${own}} > 0";
      for = "10m";
      annotations.summary = "${server} has had zones waiting for transfer for ten minutes.";
    };
  };
  provisioning = lib.optionalAttrs (provision.zones != {}) {
    IdrPdnsProvisionFailed = {
      expr = "idr_pdns_provision_failed{${files}} == 1";
      for = "2m";
      annotations.summary = "${server} cannot apply its zone declarations.";
    };
    IdrPdnsProvisionDrift = {
      expr = "idr_pdns_provision_drift{${files}} > 0";
      for = "5m";
      annotations.summary = "${server} reports differences from the declared DNS records.";
    };
    IdrPdnsProvisionSlow = {
      expr = "idr_pdns_provision_duration_seconds{${files}} > 30 or rate(idr_pdns_provision_cpu_seconds_total{${files}}[15m]) > 0.2";
      annotations.summary = "${server} takes over 30 seconds or a fifth of a CPU to reconcile zones.";
    };
  };
  rules = alerts // provisioning;
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry = lib.mkIf config.idr.telemetry.collecting {
    metrics.pdns = lib.mkIf scrape {
      format = "prometheus";
      tcp = {
        address = settings.webserver-address;
        port = settings.webserver-port;
      };
    };
    alerts.idr-pdns.rules = lib.mkIf (rules != {}) (lib.mapAttrsRecursive (_: lib.mkDefault) rules);
  };
}
