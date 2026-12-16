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
  IdrMeshAttachmentFailure = {
    expr = ''idr_mesh_attachment_oldest_issue_seconds{source="idr-mesh",reason!="capacity"} >= 300'';
    annotations.summary = "Mesh attachments for {{ $labels.template }} in {{ $labels.pool }} on {{ $labels.machine }} have a continuing {{ $labels.reason }} problem.";
  };
  IdrMeshAttachmentExcluded = {
    expr = ''idr_mesh_attachment_issues{source="idr-mesh",reason="capacity"} > 0'';
    labels.severity = "page";
    annotations.summary = "A peer limit excludes instances for {{ $labels.template }} in {{ $labels.pool }} on {{ $labels.machine }}.";
  };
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
  IdrMeshPeerCapacity = {
    expr = ''(${own "idr_mesh_peer_instances"} >= 0.8 * ${own "idr_mesh_peer_instance_limit"}) unless (${own "idr_mesh_peer_instances_excluded"} > 0)'';
    for = "5m";
    labels.severity = "warning";
    annotations.summary = "Peer {{ $labels.peer }} uses at least 80% of the instance limit for ${workload}.";
  };
  IdrMeshPeerExcluded = {
    expr = "${own "idr_mesh_peer_instances_excluded"} > 0";
    labels.severity = "page";
    annotations.summary = "The instance limit for ${workload} excludes {{ $value }} instances of peer {{ $labels.peer }}.";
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
  # IdrMeshServicesDenied reports denied reads by workload, without a mesh
  # label. Suppress the duplicate only on machines with a single mesh.
  IdrMeshDiscoveryFailing = let
    failed = ''idr_mesh_discovery_reads_total{source="idr-mesh", kind="failed"}'';
  in {
    expr = ''
      increase(${failed}[5m]) > 0
        unless on (machine) (
          ${own "idr_mesh_denied_services"} > 0
          and on (machine) count by (machine) (${failed}) == 1
        )
    '';
    for = "15m";
    annotations.summary = "The mesh agent of {{ $labels.machine }} keeps failing to read services of mesh {{ $labels.mesh }} from etcd.";
  };
  IdrMeshDiscoverySlow = {
    expr = "rate(${own "idr_mesh_discovery_read_seconds_total"}[15m]) / sum without (kind) (rate(${own "idr_mesh_discovery_reads_total"}[15m])) > 5";
    for = "15m";
    annotations.summary = "Reads from etcd for mesh {{ $labels.mesh }} on {{ $labels.machine }} average more than 5 seconds.";
  };
  # The time of reads that run at once adds up.
  IdrMeshDiscoveryBusy = {
    expr = "rate(${own "idr_mesh_discovery_read_seconds_total"}[15m]) > 0.5";
    for = "15m";
    annotations.summary = "Reads from etcd for mesh {{ $labels.mesh }} on {{ $labels.machine }} total more than half a second per second.";
  };
  # A login serves for a minute, and each one with the password costs etcd CPU.
  IdrMeshEtcdLogins = {
    expr = ''60 * rate(idr_mesh_etcd_logins_total{source="idr-mesh", kind="new"}[15m]) > 5'';
    for = "15m";
    annotations.summary = "The agent for mesh {{ $labels.mesh }} on {{ $labels.machine }} logs in to etcd with its password more than 5 times a minute.";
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
