top: {
  config,
  lib,
  ...
}: let
  # Whether a unit is enabled can depend on the mesh, which depends on this.
  workers = top.idr-lib.concatMapServices (unit: service:
    lib.optional (service.idr ? kubernetes-node.podMesh) {
      inherit unit;
      node = service.idr.kubernetes-node;
      kubelet = service.services.kubelet.idr.kubelet;
      cilium = service.services.cilium.idr.cilium.settings;
      credentials = service.services.pod-mesh.idr.secrets-used or [];
    })
  config.system.services;
  attached = lib.filter (w: w.node.podMesh != null) workers;
  clusterOf = t:
    if t.mesh.etcd or null == null
    then config.idr.mesh.defaultEtcd
    else t.mesh.etcd;
  overlaps = range: let
    bounds = map lib.toInt (lib.splitString "," range);
  in
    lib.head bounds <= config.idr.mesh.portRange.to && lib.last bounds >= config.idr.mesh.portRange.from;
  loopback = addresses: lib.all (a: lib.hasPrefix "127." a || a == "::1/128") (lib.splitString "," addresses);
in {
  config = lib.mkMerge [
    {
      assertions =
        map (w: {
          assertion =
            w.node.transport.physical
            == null
            || !config.idr.mesh.enable
            || (w.cilium.kube-proxy-replacement or false) != true
            || loopback (w.cilium.nodeport-addresses or "127.0.0.1/32,::1/128")
            || !overlaps (w.cilium.node-port-range or "30000,32767");
          message = "Worker ${w.unit} publishes NodePorts on addresses where the mesh receives WireGuard traffic, and Cilium takes the packets first. Choose a Cilium node-port-range outside idr.mesh.portRange, or keep nodeport-addresses on loopback.";
        })
        workers;
    }
    (lib.mkIf (attached != []) {
      assertions = lib.concatMap (w:
        lib.concatLists (lib.mapAttrsToList (name: t: [
            {
              # The mesh module reports a template without a cluster.
              assertion = clusterOf t == null || (config.idr.mesh.etcd.${clusterOf t} or {}).ipv6Prefix or null == t.ipv6Prefix;
              message = "Pod mesh template ${name} was declared for the mesh prefix ${t.ipv6Prefix}, which is not that of cluster ${toString (clusterOf t)} on this machine.";
            }
          ])
          w.node.podMesh.templates))
      attached;
      idr.mesh.templates = lib.mkMerge (map (w:
        lib.mapAttrs' (name: t:
          lib.nameValuePair w.node.podMeshProfiles.${name} (t.mesh
            // {
              pool = w.unit;
              detailedMetrics = t.detailedMetrics or false;
            }))
        w.node.podMesh.templates)
      attached);
      idr.mesh.attachmentReservations = lib.listToAttrs (map (w: lib.nameValuePair w.unit w.node.podMeshCapacity) attached);
      systemd.services = lib.listToAttrs (map (w:
        lib.nameValuePair "${w.unit}-pod-mesh" {
          environment.IDR_POD_MESH_LEASES = builtins.toJSON (lib.mapAttrs (_: t: config.idr.mesh.etcd.${clusterOf t}.leaseTTLSeconds or 60) w.node.podMesh.templates);
        })
      attached);
      idr.secrets-restarts = lib.concatMap (w:
        map (secret: {
          target = secret.restartTarget;
          service = "${w.unit}-pod-mesh-credentials";
        })
        w.credentials)
      attached;
      idr.privateGroups =
        map (w: {
          name = w.node.podMeshGroup;
          owner = "Pod mesh of ${w.unit}";
        })
        attached;
      systemd.tmpfiles.rules =
        ["d /run/idr-pod-mesh 0755 root root -"]
        ++ lib.concatMap (w: [
          "d /run/idr-pod-mesh/${w.unit} 0755 root root -"
          "d /run/idr-pod-mesh/${w.unit}/host 0700 root root -"
          "d /run/idr-pod-mesh/${w.unit}/worker 0700 - - -"
        ])
        attached;
    })
  ];
}
