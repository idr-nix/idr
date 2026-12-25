let
  source = ''source="idr-etcd-registration"'';
  member = "etcd {{ $labels.cluster }}@{{ $labels.member }}";
  group = "group {{ $labels.group }} of ${member}";
in {
  IdrEtcdRegistrationDisconnected = {
    expr = "idr_etcd_registration_connected{${source}} == 0";
    for = "5m";
    annotations.summary = "{{ $labels.machine }} has no WireGuard session with ${member}.";
  };
  IdrEtcdRegistrationsNearLimit = {
    expr = "idr_etcd_admission_peers{${source}} > 0.9 * idr_etcd_admission_peers_limit{${source}}";
    for = "10m";
    annotations.summary = "The ${group} uses over 90% of its registrations.";
  };
  IdrEtcdRegistrationsRefused = {
    expr = ''increase(idr_etcd_admission_registrations_total{${source},result=~"full|collision"}[10m]) > 0'';
    annotations.summary = "The ${group} refused registrations ({{ $labels.result }}).";
  };
  IdrEtcdRegistrationRejectedProofs = {
    expr = ''sum without (reason) (rate(idr_etcd_admission_dropped_total{${source},reason=~"unauthenticated|unproven"}[5m])) > 1'';
    for = "5m";
    annotations.summary = "${member} on {{ $labels.machine }} keeps receiving invalid client registration proofs.";
  };
  IdrEtcdRegistrationMaintenance = {
    expr = "idr_etcd_admission_maintenance_ok{${source}} == 0 or idr_etcd_admission_maintenance_seconds{${source}} > 2";
    for = "2m";
    annotations.summary = "Reviewing the registrations of ${member} fails or takes over two seconds.";
  };
  IdrEtcdRegistrationMetricsStale = {
    expr = "time() - node_textfile_mtime_seconds{${source}} > 300";
    annotations.summary = "{{ $labels.file }} on {{ $labels.machine }} has not been written for five minutes.";
  };
}
