## Ceph CSI

Provide Kubernetes volumes from a Ceph cluster that runs outside Kubernetes,
such as [IDR's Ceph service](../ceph/README.md). RBD gives a workload its
own disk. CephFS gives several Pods a shared filesystem. Each driver consists
of provisioners in the cluster and a node plugin on every worker that mounts
its volumes.

### Give Kubernetes access to Ceph

Each driver reaches Ceph as three CephX clients, such as `blue-rbd-a`,
`blue-rbd-b` and `blue-rbd-c`, so that its key can
[rotate](#rotate-a-key) without interruption. Declare one
[generated secret](../secrets/README.md#generate-a-sops-value) for each driver,
in a file of its own. IDR derives the keys of the three clients from it. The
example below gives the storage role all clients of each driver. There, the
pools and the filesystem `shared` already exist.

The `clients` entries also admit the [workers](../kubernetes-node/README.md) to
the monitors and daemons, and the workers import the matching peer. For
another Ceph cluster, create the same clients and the subvolume group `csi`
there, and open the monitors, OSDs and metadata servers to the workers. Give
`client` the keys of that cluster in place of `key`, as secrets in `keys.a`,
`keys.b` and `keys.c`, and the one in use as `current = "a"`.

### Install the drivers

Declare the drivers in the service that runs
[bootstrap](../kubernetes-bootstrap/README.md#the-administration-role), which
installs them. The services of the drain controller, the publisher, Ceph and the
workers take their parts from there. In this example the machine `control` runs
the administration role and `storage-a` the storage role. See
[Kubernetes on IDR](../../docs/kubernetes.md) for the services themselves.

```nix
# In the administration role
top: {config, lib, pkgs, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.administration;
  cfg = config.idr.roles.${meta.name};
  inherit (config.system.services."initialize-${meta.id}".idr.kubernetes-ceph-csi.drivers) rbd cephfs;
  clusterID = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${roles.storage.id}".idr.ceph.settings.global.fsid;
  client = name: {
    inherit name;
    key = {sopsFile = ./. + "/${name}.enc.json"; key = "key"; generate.random = {};};
  };
  driver = name: storageClass: {
    maintenance = true;
    hostWorkers = false;
    client = client "blue-${name}";
    values = {
      cephconf = ''
        [global]
        ms_bind_ipv4 = false
        ms_bind_ipv6 = true
      '';
      csiConfig = [{
        inherit clusterID;
        monitors = ["[fd00:1234::1]:3300" "[fd00:1234::2]:3300" "[fd00:1234::3]:3300"];
      }];
      storageClass = storageClass // {create = true; inherit clusterID; reclaimPolicy = "Delete";};
    };
  };
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."initialize-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.kubernetes-ceph-csi];
      idr.kubernetes-ceph-csi.drivers = lib.mapAttrs driver {
        rbd = {
          name = "block";
          pool = "rbd";
          imageFeatures = "layering";
          mapOptions = "ms_mode=prefer-crc";
        };
        cephfs = {
          name = "files";
          fsName = "shared";
          pool = "fs_data";
          kernelMountOptions = "ms_mode=prefer-crc";
        };
      };
    };
    system.services."maintenance-${meta.id}".idr.kubernetes-drain-controller = {
      managedInfrastructure = rbd.managedInfrastructure // cephfs.managedInfrastructure;
      capabilities = rbd.capabilities ++ cephfs.capabilities;
    };
    system.services."publish-${meta.id}".idr.kubernetes-state = {...}: {
      imports = [(rbd.state pkgs) (cephfs.state pkgs)];
      bootstrapUser = "blue:bootstrap";
    };
  };
}
```

```nix
# In the storage role
top: {config, lib, pkgs, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.storage;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.nixosConfigurations.control.config.system.services."initialize-${roles.administration.id}".idr.kubernetes-ceph-csi.drivers) rbd cephfs;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."ceph-${meta.id}" = {config, ...}: let
      # The workers as clients of Ceph
      workers = caps: {
        meshId = roles.workers.poolId;
        psk = config.idr.secrets.workers-psk;
        inherit caps;
      };
    in {
      idr.secrets.workers-psk = {sopsFile = ./workers-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.ceph = {
        clients =
          rbd.cephClients pkgs (workers {
            mon = "profile rbd";
            mgr = "profile rbd pool=rbd";
            osd = "profile rbd pool=rbd";
          })
          // cephfs.cephClients pkgs (workers {
            mon = "allow r";
            mgr = "allow rw";
            osd = "allow rw tag cephfs *=shared";
            mds = "allow rw fsname=shared";
          });
        cluster.fs.shared.subvolume_groups.csi = {};
      };
    };
  };
}
```

```nix
# In the `let` of the workers role
inherit (top.self.nixosConfigurations.control.config.system.services."initialize-${roles.administration.id}".idr.kubernetes-ceph-csi.drivers) rbd cephfs;
ceph = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${roles.storage.id}";

# In its pool service, added to its imports
imports = [rbd.worker cephfs.worker ceph.idr.mesh.peers.${meta.poolId}.module];
```

- `clusterID` identifies the Ceph cluster to the drivers. The monitors are
  listed by address because Pods cannot resolve `.mesh` names. The mesh
  assigns the addresses when the monitors first start, so deploy the storage
  role first and read them there with `idr-ceph ceph-<role-id> ceph mon dump`.
  The kernel clients need the `ms_mode` options for port 3300.
- The keys stay in the files of the administration role. The machines of the
  storage role become recipients of these files. Pass each machine's own `pkgs`
  to `cephClients` and `state`, so it can derive the CephX keys on its own
  architecture.
- The publisher writes only the key in use, to the separate namespaces
  `csi-rbd-keys` and `csi-cephfs-keys`. Set `bootstrapUser` once on the
  publisher so bootstrap can install grants in every imported namespace.
  Give [bootstrap](../kubernetes-bootstrap/README.md#the-administration-role)
  the publisher's bundle to create both namespaces.
- `state` also admits the provisioners to update claims in the declaration's
  [namespaces](../kubernetes-state/README.md#delegate-a-namespace), as a
  resize needs. Give other declarations with claims
  `limitedWriters = (rbd.state pkgs).limitedWriters ++ (cephfs.state pkgs).limitedWriters;`.
- `hostWorkers = false` leaves out the chart's node plugin, which only
  [workers with `isolation = "host"`](#worker-isolation) run. The drivers
  then install no privileged container, and the API servers keep
  `allow-privileged` off. Keep the driver namespaces `csi-rbd` and
  `csi-cephfs` under the control of administrators.

`values` takes the settings of the
[upstream Helm charts](https://ceph.github.io/csi-charts/). For volume
snapshots, install the snapshot CRDs and controller and set `snapshots = true`.

To give CephFS resizes their own access, add a client for them and name its
Secret in the storage class:

```nix
# In the initialize service, in a lib.mkMerge with the drivers above
idr.kubernetes-ceph-csi.drivers.cephfs = {
  clients.expand = client "blue-expand";
  values.storageClass.controllerExpandSecret = "expand";
};
```

In the storage role, add
`// cephfs.cephClientsFor pkgs "expand" (workers caps)`
with the capabilities for this operation. Rotate `blue-expand.enc.json`
independently, as below. Other operations take their own Secret the same way.
`secrets` still accepts arbitrary Secret data. A CephX key given there
directly has no overlap on rotation. Its operations fail until both roles
have deployed.

After the deployment, create a claim for each class, write to it and mount it
on another worker. **Deleting a claim deletes its volume and data in Ceph**
by default. Set `values.storageClass.reclaimPolicy = "Retain"` to keep the
data for manual recovery or cleanup. Keep the policy of an existing class
and use a new class name to change the default for new claims. Existing
volumes keep their own reclaim policy.

### Choose the workers

The charts place the drivers on all workers. If only some of them can use
Ceph, import the drivers' `worker` modules only there and set
`selectWorkers = true` in the declaration. The
[drain controller](../kubernetes-drain/README.md#worker-capabilities), which
accepts the drivers' `capabilities` as in the example, then labels each
worker that imports a driver's module, such as with
`idr.io.node-restriction.kubernetes.io/csi-rbd: "true"` after the driver's
namespace. The driver runs only there. Use the same `nodeSelector` in Pods
that mount its volumes.

The workers need a [kernel that supports Ceph clients](../ceph/README.md#clients).
The `worker` modules load `rbd` and `ceph` and close the worker's device
policy, through `modules.nixos.kubernetes-ceph-csi`, which the machine imports
with IDR's other modules.
Grant other devices that its Pods use in the worker's slice.

### Connect the provisioners

The node plugins use the worker's network. The provisioners run on the Pod
network by default, as three replicas for each driver.

On a worker with mesh transport, traffic from Pods to Ceph leaves with the
worker's mesh address, so the access granted to the workers is sufficient.
Every Pod there can reach Ceph's ports in the same way. Restrict this with an
egress NetworkPolicy where it matters.

On workers with physical transport, Pods keep their own addresses. If these
workers run the provisioners, set `values.provisioner.enableHostNetwork` to
`true`, or route the Pod ranges from the Ceph machines back to the workers.
On the host network, a Node runs at most one provisioner of each driver. Keep
one more eligible Node than replicas, so that a drained worker's provisioner
has a place to go.

A monitor keeps its address with its state. After you add or replace one,
update `monitors` from `idr-ceph ceph-<role-id> ceph mon dump` and deploy. The
drivers need one listed monitor that answers, so do this before all the listed
ones have been replaced.

### Worker isolation

Claims with a filesystem work on both kinds of
[worker](../kubernetes-node/README.md#isolation) and can move between them.

On a worker with its own user namespace, the default, the node plugin runs
as services on the machine, such as `pool-<role-id>-csi-rbd` and
`pool-<role-id>-csi-rbd-driver`. They check each request against the Kubernetes
API and map the volume's owners to the Pod. Ceph stores the same numeric owners
for both kinds of worker. Keep these limits in mind:

- File owners have to be between 0 and 65535.
- Only the kernel clients are available. CephFS needs metadata servers that
  support ID-mapped mounts.
- Raw block volumes are refused.
- An encrypted volume takes its passphrase from the Secret of its
  StorageClass (`encryptionPassphrase`). The drivers have no ServiceAccount
  with which they could ask a KMS. Set `secrets.client.encryptionPassphrase`
  to a separate file secret beside `client` so the CephX keys can still
  rotate. **Keep the passphrase unchanged** while any volume, snapshot or
  backup needs it. To replace it, use a new class and Secret and copy the
  data to new volumes. Editing the passphrase locks out existing volumes on
  their next mount.
- Kubelet reads the CephX key for mounting. Whoever controls the worker can
  use this key directly, so limit its capabilities.

On machines with a [telemetry collector](../telemetry/README.md), these
services alert when a Pod waits for its volume or requests keep failing.

With `isolation = "host"`, the node plugin is the chart's privileged
DaemonSet. It sees all processes of the machine, so use such workers only
where you trust their administrators with the whole machine. Keep the
default `hostWorkers = true` for them, and read the
[precautions](../kubernetes-control-plane/README.md#privileged-infrastructure)
before you enable `allow-privileged` on every API server. To give the last of
them their own user namespace, deploy that change with `hostWorkers = true`.
Set `hostWorkers = false`, and turn `allow-privileged` off if nothing else
needs it, only in a later deployment, after the first one has succeeded on
all of these workers.

If workers of two clusters share a machine, never use one RBD image from
both clusters.

### Raw block volumes

Claims with `volumeMode: Block` need a worker with `isolation = "host"` that
enables them:

```nix
# In the pool service
idr.kubernetes-node.isolation = "host";
idr.kubernetes-ceph-csi.rawBlock.enable = true;
```

**Root on this worker can open every RBD device mapped on the machine**,
including those of other workers. Enable the option on few workers, and only
on machines whose workers all have the same level of trust. Enabling it
requires a [drain](../kubernetes-drain/README.md#deploy-to-a-worker).

The drain controller labels the Node once the worker proves it can use raw
RBD. With Pod isolation enforced, admission adds both selectors below to Pods
that request a raw device. Set them explicitly if you deploy before enforcement.

```yaml
spec:
  nodeSelector:
    idr.io.node-restriction.kubernetes.io/raw-rbd: v1
    idr.io.node-restriction.kubernetes.io/isolation: host
  serviceAccountName: database
  containers:
    - name: database
      image: local.test/database:v1
      volumeDevices: [{name: disk, devicePath: /dev/xvda}]
  volumes:
    - name: disk
      persistentVolumeClaim: {claimName: disk}
```

Kubernetes does not support raw block devices in Pods with their own user
namespace. Authorize a dedicated ServiceAccount as an
[exception](../kubernetes-bootstrap/README.md#isolating-pods). The device
belongs to root in the container.

Raw block volumes have to be unencrypted and use the kernel client. Two
workers of one machine cannot use the same image at the same time, even with
`ReadWriteMany`. A [worker drain](../kubernetes-drain/README.md#applications)
moves a Pod with such a volume only if the claim uses `ReadWriteOnce` or
`ReadWriteOncePod`, the Pod has both selectors and another worker matches them.
A KubeVirt guest can also move by live migration with `ReadWriteMany`.
Make at most one worker per machine eligible for that guest, so the
destination is on another machine.

The machine stops probing RBD devices for filesystems, LVM and RAID. Mount
other RBD images there by their path below `/dev/rbd`, since their labels and
UUIDs are no longer available.

### Maintain the drivers

With `maintenance = true`, worker drains include the node plugins. To let a
drain move Pods with claims, also approve their classes in the drain
controller's [`storageClasses`](../kubernetes-drain/README.md#applications).
Approve a class only if its volumes can be mounted on every eligible worker.

For upgrades, deploy the bootstrap service and the workers together. The
settings of an existing StorageClass are immutable. To change them, create a
class with a new name and move the claims.

To remove a driver, first delete its claims and PersistentVolumes, or move
them to another driver, and wait until all volumes are detached. Then remove
it from the configuration. Bootstrap deletes its workloads, Services,
ConfigMaps, accounts and roles. Delete its StorageClasses, CSIDriver,
VolumeSnapshotClass if `snapshots` made one, its namespace and its keys
namespace (`secretNamespace`, `csi-<driver>-keys` by default) by hand.
Volumes retained in Ceph have to be deleted there.

If a machine fails, a lost heartbeat cannot tell you whether it is still
writing. Confirm that it is powered off before using Kubernetes'
[out-of-service taint](https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/#non-graceful-node-shutdown)
to move its volumes. Remove the taint after the Pods have moved and the
machine has recovered.

### Rotate a key

[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
replaces the secret of a driver when it is due. The clients take turns in the
order `a`, `b`, `c`: a rotation switches to the next client, whose key Ceph
already has, and prepares a new key for the client after that.

Then deploy the storage role and the publisher, in any order within a day. New
claims and mounts use the next client. A volume that is mounted keeps its client
until no Pod on its worker uses it any more. That client's key stays valid for
30 days after the rotation, or for `client.retainFor` seconds, and no routine
rotation follows before. Once the publisher has written the new client, each
worker [moves the Pods](../kubernetes-drain/README.md#stage-volumes-again) that use
such volumes in its cluster's turn, and they mount the volumes again with it.
As in a drain, a Pod moves only if the drain controller's `storageClasses`
approves its class and its disruption budget allows it. If the controller
refuses a group of volumes the worker tries smaller groups. A disruption
budget can still delay the group.

On workers with their own user namespace, the log of the node plugin's
service, such as `pool-<role-id>-csi-rbd`, names each volume that is still
mounted with the previous client, with the Pods on the worker that use it. With
telemetry, an alert names a volume that stays on the old client for a day, such
as when a disruption budget never allows the move. Then stop these Pods, or move
them yourself, before the key ends. Workers with `isolation = "host"` move Pods
and raise the alert only for volumes of the kernel clients. For a raw block
volume in `ReadWriteMany`, the worker asks the controller to move only
KubeVirt guests. Move other users yourself. The alert covers them too.
A worker with `isolation = "host"` and without a
[drain controller](../kubernetes-drain/README.md) (`rolling.enable = false`)
moves nothing and raises no alert. To see at once what remains on workers with
`isolation = "host"`, list the client of each RBD image that the machine has
mapped, and of each CephFS mount of a worker such as `pool`:

```sh
awk '{print substr($2, 1, index($2 ",", ",") - 1), $4}' /sys/bus/rbd/devices/*/config_info
findmnt -N "$(systemctl show -P MainPID pool-<role-id>-kubelet)" -t ceph -o TARGET,OPTIONS
```

A PersistentVolume names its RBD image in `spec.csi.volumeAttributes.imageName`.
The target of a CephFS mount contains the UID of its Pod.

If a key leaks, replace all three keys at once. This also switches to the next
client, so that the workers recognise the volumes that are still mounted with a
replaced key:

```sh
idr-rotate-keys --generated --force --only 'nix/role/administration/blue-rbd.enc.json#key'
```

Then deploy the storage role and the publisher, in any order. Until both have
received the change, new claims and mounts of the driver fail, and Kubernetes
retries them. Workers move Pods as after a rotation, once their check confirms
that Ceph accepts the published key. Isolated workers check once a minute
and keep the last answer while they cannot read the Secret. If an earlier
rotation is unfinished, they can still move its Pods during this gap. Those
Pods then wait for the second deployment to mount their volumes.

After a leak, a volume that is still mounted with a replaced key fails as
soon as its worker connects to a monitor again, as after a monitor restarts,
and within three days at the latest, when Ceph renews its tickets. Move the
remaining Pods yourself at once, and restart no monitor until they have moved.

For the keys of [another Ceph cluster](#give-kubernetes-access-to-ceph), first
give the client after the next one a new key there and in its secret. This
command on each worker shows whether a kernel mount still uses it. For
workers named `pool`:

```sh
/etc/idr-ceph-csi/pool-<role-id>/csi-rbd blue-rbd-c
```

Then set `current` to the next client and deploy the publisher.
