localHost: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) telemetry;
  inherit (config.idr.gatus) settings;
  inherit (settings) web;
  scrape = telemetry.collecting && settings.metrics;
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="gatus"'';
  server = "Gatus {{ $labels.source }} on {{ $labels.machine }}";
  # Alloy handles failed scrapes and recognises an idle singleton candidate.
  active = expr: "(${expr}) and on (machine, source) (up{${own}} == 1)";
  endpoint = "gatus_results_endpoint_success{${own}}";
  suite = "gatus_suite_results_success{${own}}";
  alerts = {
    IdrGatusCheckFailing = {
      expr = active "${endpoint} == 0 or ${suite} == 0";
      for = "2m";
      annotations.summary = "Check {{ $labels.key }} is failing in ${server}.";
    };
    IdrGatusCheckSlow = {
      expr = active ''
        (gatus_results_duration_seconds{${own}} > 5 and ${endpoint} == 1)
        or (gatus_suite_results_duration_seconds{${own}} > 5 and ${suite} == 1)
      '';
      for = "5m";
      annotations.summary = "Check {{ $labels.key }} takes over five seconds to succeed in ${server}.";
    };
    IdrGatusCertificateExpiring = {
      expr = active "gatus_results_certificate_expiration_seconds{${own}} < 7 * 24 * 3600";
      for = "5m";
      annotations.summary = "The certificate checked by {{ $labels.key }} in ${server} has less than a week left.";
    };
    IdrGatusCpuBusy = {
      expr = active "rate(process_cpu_seconds_total{${own}}[5m]) / go_sched_gomaxprocs_threads{${own}} > 0.9";
      for = "10m";
      annotations.summary = "${server} is using over 90% of its Go CPU budget.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config = {
    idr.gatus.settings.metrics = lib.mkDefault telemetry.collecting;
    idr.telemetry = lib.mkIf scrape {
      metrics.gatus = {
        format = "prometheus";
        tcp = {
          inherit (web) port;
          address = lib.mkDefault localHost;
        };
      };
      alerts.idr-gatus.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
    assertions = lib.optional scrape {
      assertion = ((web.tls or null) != null) == (telemetry.metrics.gatus.tcp.tls != null);
      message = "Set idr.telemetry.metrics.gatus.tcp.tls.serverName for the HTTPS scrape of ${unit} exactly when idr.gatus.settings.web.tls is set.";
    };
  };
}
