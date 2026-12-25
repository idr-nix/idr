{lib}: let
  source = ''source="idr-connectivity-lan"'';
  target = "LAN discovery on {{ $labels.machine }}";
in
  lib.mapAttrsRecursive (_: lib.mkDefault) {
    IdrLanForgedAnswers = {
      expr = "rate(idr_lan_signatures_rejected_total{${source}}[5m]) > 0";
      for = "10m";
      annotations.summary = "${target} keeps receiving answers with an invalid signature: a device on its network claims to be a trusted machine.";
    };
    IdrLanOverloaded = {
      expr = "rate(idr_lan_signatures_refused_total{${source}}[5m]) > 0 or rate(idr_lan_offers_dropped_total{${source}}[5m]) > 0";
      for = "10m";
      annotations.summary = "${target} receives more requests or offers than it handles, so that machines may not find each other.";
    };
    IdrLanSlow = {
      expr = "rate(idr_lan_refresh_seconds_total{${source}}[5m]) / rate(idr_lan_refreshes_total{${source}}[5m]) > 1 or rate(idr_lan_cpu_seconds_total{${source}}[5m]) > 0.1";
      for = "10m";
      annotations.summary = "${target} takes over a second to read the interfaces or uses over 10% of one CPU.";
    };
    IdrLanMetricsStale = {
      expr = "time() - node_textfile_mtime_seconds{${source}} > 120";
      for = "5m";
      annotations.summary = "The measurements of ${target} are stale.";
    };
  }
