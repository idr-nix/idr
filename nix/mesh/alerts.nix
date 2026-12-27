# The alerts of the source idr-mesh, on the metrics of `idr-mesh metrics`:
# its workloads by the labels `workload` and `service`, the mesh ID.
let
  own = metric: ''${metric}{source="idr-mesh"}'';
  # A candidate of a singleton that waits while another machine holds the
  # service: up, but neither registered nor running, and so without the
  # sessions and keys that peers agree on with a registered instance.
  standby = "(${own "idr_mesh_workload_singleton"} == 1 and ${own "idr_mesh_workload_up"} == 1 and ${own "idr_mesh_workload_registered"} == 0 and ${own "idr_mesh_workload_active"} == 0 and on (service) ${own "idr_mesh_workload_registered"} == 1)";
  workload = "{{ $labels.workload }} on {{ $labels.machine }}";
in {
  IdrMeshUnregistered = {
    expr = "${own "idr_mesh_workload_up"} == 1 and ${own "idr_mesh_workload_registered"} == 0 unless ${standby}";
    for = "5m";
    annotations.summary = "The mesh agent cannot register ${workload} in etcd.";
  };
  IdrMeshPeersNotApplied = {
    expr = "${own "idr_mesh_applied_revision"} != ${own "idr_mesh_discovered_revision"}";
    for = "10m";
    annotations.summary = "netd does not apply the peers that ${workload} discovered.";
  };
  IdrMeshPskMismatch = {
    expr = "${own "idr_mesh_psk_mismatches"} > 0 unless ${standby}";
    for = "10m";
    annotations.summary = "Peers of ${workload} have not agreed on its PSK.";
  };
  IdrMeshServicesDenied = {
    expr = "${own "idr_mesh_denied_services"} > 0";
    for = "10m";
    annotations.summary = "etcd does not let the mesh agent read peer services of ${workload}.";
  };
  IdrMeshProposalsPending = {
    expr = "${own "idr_mesh_pending_proposals"} > 0";
    for = "10m";
    annotations.summary = "etcd has not stored the proposed values of ${workload}.";
  };
  IdrMeshTrustMissing = {
    expr = "${own "idr_mesh_missing_trust"} > 0";
    for = "10m";
    annotations.summary = "Peer values that ${workload} trusts give it no certificate.";
  };
  IdrMeshReloadFailed = {
    expr = "${own "idr_mesh_reload_failed"} == 1";
    for = "5m";
    annotations.summary = "The last reload of ${workload} failed.";
  };
  IdrMeshFirewallOutdated = {
    expr = "${own "idr_mesh_firewall_outdated"} == 1";
    for = "10m";
    annotations.summary = "The firewall of ${workload} is not the configured one.";
  };
  IdrMeshFirewallRefused = {
    expr = "increase(${own "idr_mesh_firewall_refused_total"}[15m]) > 0";
    annotations.summary = "The firewall of ${workload} refused packets from peers.";
  };
  IdrMeshWorkloadInactive = {
    expr = "${own "idr_mesh_workload_active"} == 0 unless ${standby}";
    for = "5m";
    annotations.summary = "${workload} does not run.";
  };
  IdrMeshWorkloadRestarted = {
    expr = "increase(${own "idr_mesh_workload_restarts_total"}[15m]) > 0";
    annotations.summary = "systemd restarted ${workload} after it exited.";
  };
  IdrMeshWorkloadUnready = {
    expr = "${own "idr_mesh_workload_ready"} == 0 unless ${standby}";
    for = "5m";
    annotations.summary = "${workload} takes no new work.";
  };
  IdrMeshRestartFailed = {
    expr = ''idr_mesh_roll_phase{source="idr-mesh", phase="failed"} == 1'';
    for = "5m";
    annotations.summary = "The last rolling restart of ${workload} failed.";
  };
  IdrMeshRolloutBehind = {
    expr = "${own "idr_mesh_rollout_current"} == 0";
    for = "1h";
    annotations.summary = "${workload} does not run its deployed definition, or does not serve.";
  };
  IdrMeshValuesUnlisted = {
    expr = "${own "idr_mesh_unlisted"} > 0";
    for = "10m";
    annotations.summary = "Instances rely on none of the certificates of the value {{ $labels.value }} of ${workload}.";
  };
  IdrMeshPeersUnreachable = {
    expr = "${own "idr_mesh_wireguard_recent_handshakes"} < ${own "idr_mesh_wireguard_peers"} unless ${standby}";
    for = "10m";
    annotations.summary = "${workload} has had no recent handshake with some of its peers.";
  };
  IdrMeshNoPublicAddress = {
    expr = "${own "idr_mesh_public_addresses"} == 0";
    for = "5m";
    annotations.summary = "{{ $labels.machine }} advertises no public address to the mesh.";
  };
  # The copy keeps the time at which the mesh wrote its metrics, every 30
  # seconds; a file that the mesh never wrote, or that does not parse, has no
  # time at all.
  IdrMeshMetricsStale = {
    expr = ''time() - ${own "node_textfile_mtime_seconds"} > 120 or up{source="idr-mesh", endpoint="files"} unless on (machine) ${own "node_textfile_mtime_seconds"}'';
    for = "5m";
    annotations.summary = "The mesh metrics of {{ $labels.machine }} are stale or missing.";
  };
  IdrMeshHoldouts = {
    expr = "${own "idr_mesh_holdouts"} > 0";
    for = "1d";
    annotations.summary = "Instances still rely on an older certificate of the value {{ $labels.value }} of ${workload}.";
  };
}
