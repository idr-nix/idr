## KubeVirt

Run virtual machines as Kubernetes workloads on
[IDR workers](../kubernetes-node/README.md). The guests use Kubernetes
networking and volumes, can move between workers while they run, and can use
[PCI devices](#assign-pci-devices) of the machine.

### Choose the isolation of the workers

By default, a worker runs in its own user namespace. KubeVirt and the guests
then have no root rights on the machine, and the worker sees only the devices
it needs.

Use a worker with `idr.kubernetes-node.isolation = "host"` for guests with
raw block volumes, hugepages or realtime vCPUs. KubeVirt's handler has host
root there and sees all processes of the machine. Both kinds of worker can
share a cluster and a machine.

### Install

Declare KubeVirt in the [bootstrap service](../kubernetes-bootstrap/README.md)
`initialize`. The drain controller `maintenance` and the publisher `publish`
take their parts from there. As in the bootstrap guide, the machine `control`
runs these services in the role `administration`. In the role `workers`,
`pool` is a worker for guests, and `infra` is a worker for KubeVirt's
controllers. See [Kubernetes on IDR](../../docs/kubernetes.md) for the services
themselves.

```nix
# In the `let` of the administration role, with control as in the bootstrap guide
kv = control."initialize-${meta.id}".idr.kubevirt-cluster;

# In the initialize service, added to its imports
imports = [top.inputs.idr.modules.service.kubevirt-cluster];
idr.kubevirt-cluster = {
  guests.guests.hotplug = true;
  spec.infra.nodePlacement.nodeSelector."idr.io.node-restriction.kubernetes.io/infra" = "enabled";
};

# In the maintenance service
idr.kubernetes-drain-controller = {
  inherit (kv) managedInfrastructure;
  capabilities = kv.capabilities ++ ["infra"];
  kubevirtNamespaces = builtins.attrNames kv.state.namespaces;
};
```

```nix
# In the workers role, on the machines of `pool`. Use kvm-intel for Intel processors.
boot.kernelModules = ["kvm-amd"];

# In the pool service, added to its imports
imports = [top.inputs.idr.modules.service.kubevirt-worker];

# In the infra service
services.containerd.idr.containerd.images."k8s.io" = top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.kubevirt-images.images;
idr.kubernetes-drain.capabilities.infra = ["${pkgs.coreutils}/bin/echo" "enabled"];
```

`kubevirt-worker` preloads KubeVirt's images, including the `virt-launcher`
image that runs QEMU. Supply the guest OS separately for each virtual
machine.

The module adds KubeVirt to bootstrap's `infrastructure`, after the add-ons.
Keep the drain controller's `infrastructure` and `resources` in bootstrap, as
in its guide. They hold the admission policy that a live migration by the
controller needs, and the controller's rights in each guest namespace. [Declare
these namespaces](#run-a-guest) in the publisher's state or create them in
bootstrap's `infrastructure`.

`spec` takes the fields of KubeVirt's own
[KubeVirt resource](https://kubevirt.io/api-reference/). Its operator issues
its own certificates. Use one installation per cluster and keep the namespace
`kubevirt` under the control of administrators.

The API servers need:

- `allow-privileged`, with its
  [precautions](../kubernetes-control-plane/README.md#privileged-infrastructure)
- [API aggregation](../kubernetes-control-plane/README.md#webhooks-and-aggregated-apis)
  with a CA for the front proxy
- a [route to Services](../kubernetes-api-network/README.md) on port 443

If NetworkPolicies restrict the namespace `kubevirt`, allow `virt-api` to
reach TCP port 8186 of the handlers for guest consoles.

The [drain controller](../kubernetes-drain/README.md#worker-capabilities)
labels the Nodes of both workers once they have enrolled: `kubevirt-worker`
proves the label `kubevirt` that KubeVirt's handler needs, and `infra` the
label that the example chooses for KubeVirt's controllers. List both on the
controller, or it waits for them.

### Run a guest

Guests run in launcher Pods that share the worker's user namespace, unlike
[ordinary Pods](../kubernetes-bootstrap/README.md#isolating-pods). `guests`
authorizes this in the listed namespaces, for the Pods that KubeVirt's
controller creates there. Nobody can change their containers. Apart from
[volume attachment Pods](#storage), other Pods in these namespaces are
isolated as anywhere else.

A virtual machine there, with a Service:

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata: {name: db, namespace: guests}
spec:
  runStrategy: Always
  template:
    metadata:
      labels: {app: db}
      annotations: {idr.io/disposable-empty-dir: "true"}
    spec:
      evictionStrategy: LiveMigrateIfPossible
      domain:
        cpu: {cores: 2}
        memory: {guest: 2Gi}
        devices:
          disks:
            - {name: system, disk: {bus: virtio}}
            - {name: data, disk: {bus: virtio}}
          interfaces: [{name: default, masquerade: {}}]
      networks: [{name: default, pod: {}}]
      volumes:
        - name: system
          containerDisk: {image: "idr.invalid/guest:v1", imagePullPolicy: Never}
        - name: data
          persistentVolumeClaim: {claimName: db}
---
apiVersion: v1
kind: Service
metadata: {name: db, namespace: guests}
spec:
  selector: {app: db}
  ports: [{port: 5432}]
```

With [`masquerade`](https://kubevirt.io/user-guide/network/interfaces_and_networks/#masquerade),
the guest gets a private address. KubeVirt translates traffic through the
launcher Pod's address. Cilium applies network policies to that Pod. Clients
can use `db.guests.svc:5432` even when migration changes the Pod address.
Allow for connections to break during the move. With `LiveMigrateIfPossible`,
a [drain](../kubernetes-drain/README.md#storage-drivers-and-virtual-machines)
restarts a guest that cannot migrate on another worker.

KubeVirt takes the guest hardware settings from `spec.template.spec.domain`.
Here the system disk starts from a container image. Keep data that must
survive a restart on the persistent volume.

To manage the guest namespaces with a
[state declaration](../kubernetes-state/README.md#delegate-a-namespace),
import `state` of the KubeVirt declaration alongside the
[add-ons' `state`](../kubernetes-addons/README.md#install) for Cilium.

```nix
# In the publish service of blue, in its idr.kubernetes-state, with `kv` and
# `addons` from the role
imports = [addons.state kv.state];
bootstrapUser = "blue:bootstrap";
maintenance = "blue:drain";
namespaces.guests = {
  publisherRules = [{
    apiGroups = ["kubevirt.io"];
    resources = ["virtualmachines"];
    verbs = ["get" "create" "patch"];
  }];
  # The virtual machine and its Service
  files = [./db.yaml];
};
```

`state` declares every namespace of `guests` and admits KubeVirt's own service
accounts there. It sets `podSecurity` to `baseline` for the whole namespace,
so keep other applications out of it. Set `bootstrapUser` and `maintenance`
to the usernames of bootstrap and the drain controller. If the guest
namespaces belong to several declarations, import only each
declaration's own, such as `{namespaces.guests = kv.state.namespaces.guests;}`.

Declare the guest images on every worker that can run them, as described in
[images for live migration](../containerd-images/README.md#images-for-live-migration).
A guest that started before its image had a digest has to restart once before
it can migrate.

Limit the worker's slice, for example with `idr.slice.settings.MemoryMax`, to
leave resources for the rest of the machine. For guests with AMD SEV or
VSOCK, set `idr.kubevirt.devices = ["sev" "vhost-vsock"]` on the worker.

### Storage

Guests that should move between workers need `ReadWriteMany` volumes, such
as [CephFS](../kubernetes-ceph-csi/README.md) or a shared
[raw block volume](../kubernetes-ceph-csi/README.md#raw-block-volumes).
Volumes persist independently of the virtual machine.

A local volume ties the guest to its worker. In the virtual machine's
template, set `nodeSelector."kubernetes.io/hostname"` to that worker and
`evictionStrategy: None`, so that a [drain](#maintain-workers-and-guests) can
restart the guest there. On a worker with its own user namespace, the files
have to belong to the worker's IDs. Add 107, the ID of the guest process, to
the worker's root ID from
`jq .ids.root.uid /run/idr-kubernetes-runtime/pool-<role-id>.json` and use the
sum as owner and group.

For raw block volumes, enable them on a [worker with host
isolation](../kubernetes-ceph-csi/README.md#raw-block-volumes) and add that
guide's two labels to the virtual machine's `nodeSelector`.

`hotplug = true` in `guests` allows attaching filesystem volumes to running
guests in that namespace. It covers only the Pods that KubeVirt creates for
this purpose. A worker with host isolation also needs
`idr.kubevirt.filesystemHotplug = true`, which makes the volumes of all its
Pods visible on the machine. Raw block volumes cannot be attached to running
guests.

### Assign PCI devices

Define the device [on the machine](../pci/README.md) and claim it on the
worker. All functions of its IOMMU group go to the same worker.

```nix
# In the machine's configuration
{
  idr.pci.devices.gpu = {
    address = "0000:41:00.0";
    vendorId = "10de";
    deviceId = "2684";
    driver = "vfio-pci";
    bindOnlyDevices = ["0000:41:00.1"];
  };
  system.services."pool-${top.self.idr.meta.roles.workers.id}".idr.pci.devices.gpu = {};
}
```

Name the device in `spec` of the KubeVirt declaration:

```nix
# In the initialize service
idr.kubevirt-cluster.spec.configuration = {
  developerConfiguration.featureGates = ["HostDevices"];
  permittedHostDevices.pciHostDevices = [
    {pciVendorSelector = "10de:2684"; resourceName = "example.com/gpu";}
  ];
};
```

In the virtual machine, add
`hostDevices: [{name: gpu, deviceName: example.com/gpu}]` under
`domain.devices`. Such a guest cannot migrate.

The guest's entire memory stays locked in RAM and counts towards the limit
of the worker's slice. On a worker with host isolation, also set
`services.containerd.systemd.service.serviceConfig.LimitMEMLOCK` above the
memory of its largest such guest.

### Maintain workers and guests

A [worker drain](../kubernetes-drain/README.md#storage-drivers-and-virtual-machines)
migrates guests that are declared as in the example and that KubeVirt reports
as live migratable, and restarts the others on another worker. Such a guest
that no other worker can host, as with a PCI device that only its worker has,
shuts down for the drain and starts again once its worker reopens, after the
boot at a shutdown. So does a guest with a [local volume](#storage).
A change to a worker's devices or to `filesystemHotplug` requires a drain.

Before a drain, stop guests that cannot migrate and have a raw block volume
in `ReadWriteMany`. A guest with hotplugged volumes can only move by live
migration. If it would restart, detach those volumes first or stop the guest.
When a change or a shutdown drains [several workers of one cluster
together](../kubernetes-drain/README.md#several-workers-on-one-machine),
move or stop all their guests first. Otherwise the change fails, and a
shutdown stops the guests without a drain.

Guests keep running when you upgrade containerd or KubeVirt. An IDR update
advances KubeVirt by one minor release at most, the step that
[KubeVirt supports](https://kubevirt.io/user-guide/cluster_admin/updating_and_deletion/).
Deploy it to all machines like any other change. Until a worker has the new
images, KubeVirt's Pods there wait for them. A rollback of the machines
restores the previous images, but check first that KubeVirt supports the step
back. If you skip IDR updates, deploy each minor release of KubeVirt in turn,
once `status.observedKubeVirtVersion` of the `KubeVirt` resource shows the
previous one. A deployment that would skip one fails before it changes
KubeVirt, and its error names both releases.

To [retire a worker](../kubernetes-drain/README.md#retire-a-worker), first
copy any local data you need and give pinned guests another worker. A
retired worker never reopens for them. To remove KubeVirt:

1. Stop all guests and keep the volumes you need.
2. Delete the `KubeVirt` resource while its operator still runs and wait
   until it is gone.
3. Then remove the declaration and the worker imports. Bootstrap deletes the
   operator.

Removing only the declaration deletes the operator but leaves what it
installed running.
