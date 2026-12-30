{web}: {
  config,
  lib,
  ...
}: let
  own = ''source=${builtins.toJSON config.systemd.unitName},endpoint="dnsdist"'';
  server = "dnsdist {{ $labels.source }} on {{ $labels.machine }}";
  increase = name: "increase(dnsdist_${name}{${own}}[5m])";
  rate = name: "rate(dnsdist_${name}{${own}}[5m])";
  failures = increase "frontend_servfail";
  questions = increase "queries";
  # Only UDP updates the latency histogram. Other protocols keep their
  # moving average in microseconds even after traffic stops.
  slow = increase "latency_slow";
  slowAverage = protocol: selector: {
    expr = ''
      dnsdist_latency_${lib.toLower protocol}_avg100{${own}} > 1000000
      and sum without (frontend, proto, thread) (increase(dnsdist_frontend_responses{${own},${selector}}[5m])) >= 5
    '';
    for = "5m";
    annotations.summary = "${server} has averaged over a second per ${protocol} answer for five minutes.";
  };
  rules = {
    IdrDnsdistBackendDown = {
      expr = "dnsdist_server_status{${own}} == 0";
      for = "3m";
      annotations.summary = "${server} cannot reach {{ $labels.address }}.";
    };
    IdrDnsdistFailures = {
      expr = "${failures} >= 5 and ${failures} > 0.01 * ${questions}";
      annotations.summary = "${server} returned SERVFAIL for at least five queries and over 1% of queries in five minutes.";
    };
    IdrDnsdistSlowAnswers = {
      expr = "${slow} >= 5 and ${slow} > 0.05 * ${increase "latency_count"}";
      annotations.summary = "${server} took at least a second for five or more UDP answers and over 5% of UDP answers in five minutes.";
    };
    IdrDnsdistSlowTCPAnswers = slowAverage "TCP" ''proto=~"TCP|TCP [(]DNSCrypt[)]"'';
    IdrDnsdistSlowDoTAnswers = slowAverage "DoT" ''proto="TCP (DNS over TLS)"'';
    IdrDnsdistSlowDoHAnswers = slowAverage "DoH" ''proto="TCP (DNS over HTTPS)"'';
    IdrDnsdistCpuBusy = {
      expr = "${rate "cpu_user_msec"} + ${rate "cpu_sys_msec"} > 900";
      for = "10m";
      annotations.summary = "${server} uses over 90% of one CPU.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry = lib.mkIf (config.idr.telemetry.collecting && web != []) {
    metrics.dnsdist = {
      format = "prometheus";
      tcp = lib.head web;
    };
    alerts.idr-dnsdist.rules = lib.mapAttrsRecursive (_: lib.mkDefault) rules;
  };
}
