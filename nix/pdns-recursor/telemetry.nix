_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr.pdns-recursor.settings) webservice;
  # A password protects /metrics too. Custom listeners replace address and port.
  scrape = webservice.webserver && lib.elem (webservice.password or null) [null ""] && webservice.listen == [];
  own = ''source=${builtins.toJSON config.systemd.unitName},endpoint="pdns-recursor"'';
  server = "PowerDNS Recursor {{ $labels.source }} on {{ $labels.machine }}";
  increase = metric: "increase(pdns_recursor_${metric}{${own}}[5m])";
  excessive = metric: fraction: total: "${increase metric} >= 5 and ${increase metric} > ${fraction} * ${total}";
  questions = increase "questions";
  rules = {
    IdrPdnsRecursorFailures = {
      expr = excessive "servfail_answers" "0.01" questions;
      annotations.summary = "${server} returned SERVFAIL for at least five queries and over 1% of queries in five minutes.";
    };
    IdrPdnsRecursorDnssecBogus = {
      expr = excessive "dnssec_result_bogus" "0.01" (increase "dnssec_validations");
      annotations.summary = "${server} marked at least five answers and over 1% of DNSSEC validations as bogus in five minutes.";
    };
    IdrPdnsRecursorSlowAnswers = {
      expr = excessive "answers_slow" "0.05" questions;
      annotations.summary = "${server} took over a second to answer at least five queries and over 5% of queries in five minutes.";
    };
    IdrPdnsRecursorOverloaded = {
      expr = ''
        ${increase "over_capacity_drops"} > 0 or ${increase "query_pipe_full_drops"} > 0
        or ${increase "too_old_drops"} > 0 or ${increase "resource_limits"} > 0
      '';
      annotations.summary = "${server} dropped queries or aborted resolution due to local limits.";
    };
    IdrPdnsRecursorCachePressure = {
      expr = ''
        pdns_recursor_cache_entries{${own}} > 0.9 * pdns_recursor_max_cache_entries{${own}}
        and ${questions} >= 100 and ${increase "cache_misses"} > 0.9 * ${questions}
      '';
      for = "10m";
      annotations.summary = "The record cache of ${server} is over 90% full and over 90% of queries miss the cache.";
    };
    IdrPdnsRecursorThreadBusy = {
      expr = "rate(pdns_recursor_cpu_msec{${own}}[5m]) > 900";
      for = "10m";
      annotations.summary = "Thread {{ $labels.thread }} of ${server} has used over 90% of one CPU for ten minutes.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config.idr.telemetry = lib.mkIf (config.idr.telemetry.collecting && scrape) {
    metrics.pdns-recursor = {
      format = "prometheus";
      tcp = {inherit (webservice) address port;};
    };
    alerts.idr-pdns-recursor.rules = lib.mapAttrsRecursive (_: lib.mkDefault) rules;
  };
}
