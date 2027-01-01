## Workers for Pods on the mesh

A worker connects bound Pods to the mesh before their containers start. The
[Pod mesh guide](../README.md) describes the declaration of these Pods.
Other Pods on the worker are unaffected.

### Set up a worker

Import the `workerModule` of the controller's
[declaration](../README.md#declare-a-service) next to the
[worker](../../kubernetes-node/README.md) in every pool that should run bound
Pods. Here the machine `control` runs the controller.

```nix
# In the workers role
top: {config, lib, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.workers;
  cfg = config.idr.roles.${meta.name};
  control = top.self.nixosConfigurations.control.config.system.services;
  mesh = control."pod-mesh-${roles.administration.id}".idr.kubernetes-pod-mesh.declaration;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."pool-${meta.id}" = {
      imports = [
        top.inputs.idr.modules.service.kubernetes-node
        mesh.workerModule
      ];
      # ... mesh ID, peers, API, enrollment and drain controller
      idr.kubernetes-drain.rolling.enable = true;
    };
  };
}
```

A worker reads the secrets of every template that it offers. To run the Pods
of some templates only, import `(mesh.workerModuleFor ["voice"])` in place of
`mesh.workerModule`. On a running worker, the deployment that leaves a template
out takes its Pods there off the mesh. Cordon the worker and move them first,
and uncordon it afterwards.

The machine joins the mesh cluster with the declaration's `ipv6Prefix`, by
default that of the controller. The [add-ons](../../kubernetes-addons/README.md)
set the `clusterDNS` that bound Pods need. Without them, set it in the
kubelet's `settings`.

The [drain controller](../../kubernetes-drain/README.md#worker-capabilities)
marks a worker as eligible once it implements the current template and has its
credentials. Bound Pods stay Pending without this mark, so coordinated
maintenance has to be enabled as shown.

### Names

Bound Pods use a name server of the worker for mesh and cluster names.

| Name | Answer |
|---|---|
| A peer's `names` | The peer's ready instances, or `SERVFAIL` if there are none |
| `<service ID>.mesh` | The ready instances of the service |
| `<instance>.<service ID>.mesh` | That instance, also while it is not ready |
| Other names | The answer of the servers in kubelet's `clusterDNS` |

Queries to `clusterDNS` come from the Pod's own address. Allow them in its
NetworkPolicies. For Pods with name servers of their own, set `dns = false` in
the template. They then do not resolve mesh names.

### Capacity

Each bound Pod takes a port of the machine's `idr.mesh.portRange`. The default
range has 2,767 ports for all mesh workloads of the machine. A worker reserves
one for each Pod that `maxPods` in its kubelet's `settings` allows. If a
[budget](../../kubernetes-node/README.md#maintenance) raises `maxPods`, set
`podMeshCapacity` to at least that number.

To reserve fewer, set `scheduleCapacity = true` in the declaration and a limit
on the worker. The scheduler then counts bound Pods separately.

```nix
# In the pool service
idr.kubernetes-node.podMeshCapacity = 40;
```

On a worker with a physical network that exposes NodePorts beyond loopback,
choose a Cilium `node-port-range` outside `idr.mesh.portRange`.

### Operation

If a Pod stays in `ContainerCreating`, read its events and the journal of
`<worker>-pod-mesh`, here `pool-<role-id>-pod-mesh`. Starting a bound Pod needs
the API server and, unless the template sets `required = false`, the mesh's etcd.
Running Pods keep their mesh connections while the API server, etcd or the
worker's Pod mesh service restarts.

With a [telemetry collector](../../telemetry/README.md), the worker exports
metrics that start with `idr_pod_mesh_`. Alerts report refused or waiting
credentials, failed or slow connections to the mesh and lost contact with the
API server. While contact is lost, the worker does not learn of withdrawn
bindings. Set `detailedMetrics = true` in a template for
[mesh metrics](../../mesh/README.md#monitoring) of each Pod.
