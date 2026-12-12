# The alerts of the source idr-etcd, a group for each kind of its metrics
# files, each declared where its files are: a group is the same on every
# machine that has it.
let
  own = metric: ''${metric}{source="idr-etcd"}'';
  # The copies of the files keep the time of their writing; the collector
  # labels the time with the copy's path, which ends in the declaration's
  # name.
  written = kind: ''node_textfile_mtime_seconds{source="idr-etcd", file=~".*/${kind}-[^/]*"}'';
in {
  # Of the members that issue their certificates, at a start and each day.
  certificates = {
    # Below what a member has left while its runs succeed, whatever its
    # certDays, 3 at least: it issues again within 37 hours, the 12 in which
    # a run keeps a certificate and the 25 between two daily runs.
    IdrEtcdCertificateExpiring = {
      expr = "${own "idr_etcd_certificate_expiry_seconds"} - time() < 86400";
      annotations.summary = "The certificate of etcd member {{ $labels.member }} on {{ $labels.machine }} expires in less than a day.";
    };
    # The daily run starts within an hour after midnight.
    IdrEtcdCertificateMetricsStale = {
      expr = "time() - ${written "certificate"} > 26 * 3600";
      annotations.summary = "{{ $labels.file }} on {{ $labels.machine }} has not been written for more than a day.";
    };
  };
  # Of the proxies that trust a certificate authority, every five minutes.
  trust = {
    IdrEtcdTrustFarBehind = {
      expr = "${own "idr_etcd_trust_cross_certificates"} >= 3";
      for = "15m";
      annotations.summary = "{{ $labels.client }} on {{ $labels.machine }} accepts a member only through {{ $value }} replacements of its certificate authority.";
    };
    IdrEtcdTrustRefused = {
      expr = "${own "idr_etcd_trust_refused_endpoints"} > 0";
      for = "15m";
      annotations.summary = "{{ $labels.client }} on {{ $labels.machine }} cannot reach or verify {{ $value }} of its etcd endpoints.";
    };
    IdrEtcdTrustRemembered = {
      expr = "${own "idr_etcd_trust_remembered"} > 0";
      for = "1d";
      annotations.summary = "{{ $labels.client }} on {{ $labels.machine }} still trusts a replaced certificate authority, which a member still uses.";
    };
    IdrEtcdTrustMetricsStale = {
      expr = "time() - ${written "trust"} > 900";
      annotations.summary = "{{ $labels.file }} on {{ $labels.machine }} has not been written for 15 minutes.";
    };
  };
}
