# Tests of the mesh's alerts, which promtool runs while a machine with a
# collector is built: series of the source idr-mesh as the collector stamps
# them, for the rules whose logic a glance does not show.
{lib, ...}: let
  # Labels of the source's file, as the collector puts them.
  stamped = machine: {
    source = "idr-mesh";
    job = "idr-mesh";
    instance = machine;
    endpoint = "files";
    inherit machine;
  };
  render = labels: lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") labels);
  series = name: labels: values: {
    series = "${name}{${render labels}}";
    inherit values;
  };
  copy = machine: stamped machine // {file = "/run/idr-telemetry/files/idr-mesh/mesh.prom";};
  workload = machine: name: service:
    stamped machine
    // {
      inherit service;
      workload = name;
    };
  # A workload's state, each value constant: singleton, up, registered, running.
  state = labels: singleton: up: registered: active: [
    (series "idr_mesh_workload_singleton" labels "${toString singleton}x20")
    (series "idr_mesh_workload_up" labels "${toString up}x20")
    (series "idr_mesh_workload_registered" labels "${toString registered}x20")
    (series "idr_mesh_workload_active" labels "${toString active}x20")
  ];
  # A singleton that m1 holds and m2 waits for, one that no machine holds,
  # and a workload of many instances that runs on m1 unregistered, serves on
  # m2 and does not start on m3.
  owner = workload "m1" "gateway" "5e0000000001";
  standby = workload "m2" "gateway" "5e0000000001";
  unheld = machine: workload machine "vpn" "5e0000000002";
  unregistered = workload "m1" "app" "a00000000001";
  serving = workload "m2" "app" "a00000000001";
  stopped = workload "m3" "app" "a00000000001";
  # What an agent asked of etcd, for the mesh of one etcd cluster.
  mesh = machine: stamped machine // {mesh = "fd00:0000:0001";};
  ofKind = kind: machine: mesh machine // {inherit kind;};
  reads = kind: machine: series "idr_mesh_discovery_reads_total" (ofKind kind machine);
  readSeconds = machine: series "idr_mesh_discovery_read_seconds_total" (mesh machine);
  newLogins = machine: series "idr_mesh_etcd_logins_total" (ofKind "new" machine);
  otherMesh = ofKind "failed" "m5" // {mesh = "fd00:0000:0002";};
  alert = name: labels: summary: {
    eval_time = "10m";
    alertname = name;
    exp_alerts =
      map (labels: {
        exp_labels = labels;
        exp_annotations.summary = summary labels;
      })
      labels;
  };
in {
  idr.telemetry.sources.idr-mesh.alerts.idr-mesh.tests = [
    {
      interval = "1m";
      input_series = [
        # Written every 30 seconds, written last at the start, never written.
        (series "node_textfile_mtime_seconds" (copy "m1") "0+60x20")
        (series "node_textfile_mtime_seconds" (copy "m2") "0x20")
        (series "up" (stamped "m1") "1x20")
        (series "up" (stamped "m2") "1x20")
        (series "up" (stamped "m3") "1x20")
      ];
      alert_rule_test = [
        (alert "IdrMeshMetricsStale" [(copy "m2") (stamped "m3")] (labels: "The mesh metrics of ${labels.machine} are stale or missing."))
      ];
    }
    {
      interval = "1m";
      input_series =
        state owner 1 1 1 1
        ++ state standby 1 1 0 0
        ++ state (unheld "m1") 1 1 0 0
        ++ state (unheld "m2") 1 1 0 0
        ++ state unregistered 0 1 0 1
        ++ state serving 0 1 1 1
        ++ state stopped 0 1 0 0
        ++ [
          (series "idr_mesh_workload_ready" owner "1x20")
          (series "idr_mesh_workload_ready" standby "0x20")
          (series "idr_mesh_workload_ready" stopped "0x20")
          (series "idr_mesh_psk_mismatches" standby "2x20")
          (series "idr_mesh_psk_mismatches" unregistered "1x20")
          (series "idr_mesh_wireguard_peers" standby "2x20")
          (series "idr_mesh_wireguard_recent_handshakes" standby "0x20")
        ];
      alert_rule_test = [
        (alert "IdrMeshUnregistered" [unregistered stopped (unheld "m1") (unheld "m2")] (labels: "The mesh agent cannot register ${labels.workload} on ${labels.machine} in etcd."))
        (alert "IdrMeshWorkloadInactive" [stopped (unheld "m1") (unheld "m2")] (labels: "${labels.workload} on ${labels.machine} does not run."))
        (alert "IdrMeshWorkloadUnready" [stopped] (labels: "${labels.workload} on ${labels.machine} takes no new work."))
        (alert "IdrMeshPskMismatch" [unregistered] (labels: "Peers of ${labels.workload} on ${labels.machine} have not agreed on its PSK."))
        (alert "IdrMeshPeersUnreachable" [] (_: ""))
      ];
    }
    {
      interval = "1m";
      input_series = [
        # Many quick reads and logins, few slow reads, and reads that fail.
        (reads "incremental" "m1" "0+60x45")
        (readSeconds "m1" "0+60x45")
        (newLogins "m1" "0+6x45")
        (reads "incremental" "m2" "0+1x45")
        (readSeconds "m2" "0+10x45")
        (newLogins "m2" "0+1x45")
        (reads "failed" "m3" "0+2x45")
        (readSeconds "m3" "0+0x45")
        # Reads that fail because etcd denies a service.
        (reads "failed" "m4" "0+2x45")
        (series "idr_mesh_denied_services" (workload "m4" "app" "a00000000001") "1x45")
        # One denial while reads fail in two meshes on the same machine.
        (reads "failed" "m5" "0+2x45")
        (series "idr_mesh_discovery_reads_total" otherMesh "0+1x45")
        (series "idr_mesh_denied_services" (workload "m5" "app" "a00000000001") "1x45")
      ];
      alert_rule_test = map (test: test // {eval_time = "40m";}) [
        (alert "IdrMeshDiscoveryFailing" [(ofKind "failed" "m3") (ofKind "failed" "m5") otherMesh] (labels: "The mesh agent of ${labels.machine} keeps failing to read services of mesh ${labels.mesh} from etcd."))
        (alert "IdrMeshDiscoverySlow" [(mesh "m2")] (labels: "Reads from etcd for mesh ${labels.mesh} on ${labels.machine} average more than 5 seconds."))
        (alert "IdrMeshDiscoveryBusy" [(mesh "m1")] (labels: "Reads from etcd for mesh ${labels.mesh} on ${labels.machine} total more than half a second per second."))
        (alert "IdrMeshEtcdLogins" [(ofKind "new" "m1")] (labels: "The agent for mesh ${labels.mesh} on ${labels.machine} logs in to etcd with its password more than 5 times a minute."))
      ];
    }
  ];
}
