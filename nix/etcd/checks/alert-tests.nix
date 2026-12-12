# Tests of the etcd module's alerts, which promtool runs while a machine with
# a collector and the groups is built: the staleness of each kind of metrics
# file, as the collector labels the copies, and the expiry of a certificate
# that the least certDays leaves.
{lib, ...}: let
  copy = machine: name: {
    source = "idr-etcd";
    job = "idr-etcd";
    instance = machine;
    endpoint = "files";
    file = "/run/idr-telemetry/files/idr-etcd/${name}.prom";
    inherit machine;
  };
  series = name: labels: values: {
    series = "${name}{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") labels)}}";
    inherit values;
  };
  written = series "node_textfile_mtime_seconds";
  stale = name: at: labels: {
    eval_time = at;
    alertname = name;
    exp_alerts =
      map (labels: {
        exp_labels = labels;
        exp_annotations.summary = "${labels.file} on ${labels.machine} has not been written for ${
          if name == "IdrEtcdCertificateMetricsStale"
          then "more than a day"
          else "15 minutes"
        }.";
      })
      labels;
  };
in {
  idr.telemetry.sources.idr-etcd.alerts = {
    idr-etcd-certificates.tests = [
      {
        interval = "1h";
        input_series = [
          # Written last at the start; written at the start and 25 hours later,
          # the longest gap between daily runs; a file of the other group.
          (written (copy "m1" "certificate-main_alpha") "0x30")
          (written (copy "m2" "certificate-main_beta") "0x24 90000x6")
          (written (copy "m1" "trust-main") "0x30")
          # Valid for three days from the start; a run 11 hours later keeps
          # it, and the next issues again 37 hours after the start.
          (series "idr_etcd_certificate_expiry_seconds" {
            source = "idr-etcd";
            member = "main@gamma";
          } "259200x36 392400x3")
        ];
        alert_rule_test = [
          (stale "IdrEtcdCertificateMetricsStale" "26h" [])
          (stale "IdrEtcdCertificateMetricsStale" "27h" [(copy "m1" "certificate-main_alpha")])
          {
            eval_time = "36h";
            alertname = "IdrEtcdCertificateExpiring";
            exp_alerts = [];
          }
        ];
      }
    ];
    idr-etcd-trust.tests = [
      {
        interval = "5m";
        input_series = [
          # Written every five minutes; written last at the start; a file of
          # the other group.
          (written (copy "m1" "trust-main") "0+300x12")
          (written (copy "m2" "trust-main") "0x12")
          (written (copy "m1" "certificate-main_alpha") "0x12")
        ];
        alert_rule_test = [
          (stale "IdrEtcdTrustMetricsStale" "15m" [])
          (stale "IdrEtcdTrustMetricsStale" "20m" [(copy "m2" "trust-main")])
        ];
      }
    ];
  };
}
