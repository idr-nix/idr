## Ceph

Run the cluster as one service on the [service mesh](../mesh/README.md).
Its instances share a mesh ID and a cluster declaration. Start
[identical control VMs](#identical-control-vms) for monitors and managers
and [identical storage VMs](#identical-storage-vms) for OSDs, or place
daemons explicitly. Applications, RADOS gateways and NFS servers connect
as separate mesh services.

### Configure the cluster

Configure the mesh on each machine. Define the `ceph` service in the
storage role. Set the mesh ID and all `idr.ceph` options inside that service,
including the cluster's FSID, monitor IDs and keys. Generate the FSID once
with `uuidgen`. IDR generates the WireGuard preshared keys. Run
`idr-rotate-keys --generated` in the owning checkout or in CI to run
the [cephx key generators](../secrets/README.md#run-a-generator-in-ci)
before deploying. Each cephx key stays fixed until you
[replace it](#rotate-keys). For kernel RBD maps and CephFS mounts,
see [Clients](#clients). The role declares the service's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/storage/flake-module.nix
idr.meta.roles.storage.cephId = "c0c0c0c0c0c0";
```

```nix
# nix/role/storage/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.storage;
  cfg = config.idr.roles.${meta.name};
  cephxKey = file: {
    sopsFile = file;
    key = "key";
    rotate = null;
    generate.script = ''
      key="$(${pkgs.ceph}/bin/ceph-authtool --gen-print-key)"
      printf %s "$key" > "$out"
    '';
  };
in {
  key = toString ./nixos-module.nix;

  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the storage role";
    daemons = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
      description = "Local Ceph daemon settings.";
    };
    dataDir = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
      description = "Storage of the machine for the state of Ceph, as idr.dataDirs.default of its service.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-ceph-admin
    ];
    system.services."ceph-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.ceph];
      idr.mesh.id = meta.cephId;
      idr.dataDirs = lib.mkIf (cfg.dataDir != {}) {default = cfg.dataDir;};
      idr.ceph = {
        daemons = cfg.daemons;
        settings.global.fsid = "6f1c2a34-9d0e-4b7a-8c15-2e9f0a1b3c4d";
        mons = ["a" "b" "c"];
        psk = {sopsFile = ./cluster-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        keys.mon = cephxKey ./mon.enc.json;
        keys.admin = cephxKey ./admin.enc.json;
        cluster.auth = {
          "mgr.a".key = cephxKey ./mgr-a.enc.json;
          "mgr.b".key = cephxKey ./mgr-b.enc.json;
          "mds.a".key = cephxKey ./mds-a.enc.json;
          "osd.0".key = cephxKey ./osd-0.enc.json;
          "osd.1".key = cephxKey ./osd-1.enc.json;
          "osd.2".key = cephxKey ./osd-2.enc.json;
        };
      };
    };
  };
}
```

Monitors share the `mon.` key. Each machine with a monitor needs both
`keys.mon` and `keys.admin`. It also reads the cephx keys in `cluster.auth`
and `clients`, and the S3 secret keys in `cluster.rgw.users`. Other storage
machines read the cephx keys for their own daemons and the `client.crash`
key if declared. Every cluster instance reads the PSKs for its mesh peers.
Keep each key in a separate SOPS file.
List machines from other projects in the source's `recipientMachines`.
See [runtime secrets](../secrets/README.md#secrets-in-module-options).

Enable the storage role on each storage machine. List only the local daemons
in the role's `daemons` option. Managers, OSDs and metadata servers get
default cephx capabilities for their roles. Set `cluster.auth."<entity>".caps`
to supply your own.

```nix
# nix/machine/storage-a/configuration.nix
idr.roles.${top.self.idr.meta.roles.storage.name} = {
  enable = true;
  daemons = {
    mon.a = {};
    mgr.a = {};
    mds.a = {};
    osd."0".device = "/dev/disk/by-id/nvme-example-a";
  };
};
```

In this example, give `storage-b` the daemons `mon.b`, `mgr.b` and
`osd."1"`, and `storage-c` the daemons `mon.c` and `osd."2"`. Give each
OSD its own blank block device. The machines publish their monitors' mesh
addresses. A new monitor waits until it knows the addresses of **all** IDs in
`mons` before it initializes its store. The monitors can then form a quorum.
The other daemons wait for it and for their keys, so deploy the machines
together or in turns. The journal of a waiting unit says what it waits for.

When a monitor moves to another mesh address, the remaining monitors
must still have quorum to update its address. Move one monitor at a
time and wait for it to rejoin before moving another.

Monitor stores and OSD directories live under
`/var/lib/private/idr-ceph-ceph-<role-id>`.
Keep this directory across reboots on each storage machine.
See [persistent data](../preset/README.md#persistent-data). To keep it on
storage of the machine's own, set the role's `dataDir` there, as a
[data directory](../systemd/README.md#data-directories-of-modular-services)
of the service.
A monitor that loses its store rejoins as a new monitor. If all monitors
lose their stores, the cluster stops. Ceph can rebuild a monitor store
from the OSDs, with [limits on what it can recover](https://docs.ceph.com/en/tentacle/rados/troubleshooting/troubleshooting-mon/#recovery-using-osds).

### Administration

The storage role installs `idr-ceph-admin`. On a machine with a monitor,
run `idr-ceph <service> <program> ...` as root. Use the name from
`system.services` for `<service>`, here `ceph-<role-id>`. The wrapper runs
the program in that service's mesh network with its `ceph.conf` and the
`client.admin` keyring.

```console
# idr-ceph ceph-<role-id> ceph status
# idr-ceph ceph-<role-id> ceph quorum_status
# idr-ceph ceph-<role-id> rbd ls rbd
```

### Daemon settings and central configuration

Write `idr.ceph.settings` like `ceph.conf`, using Ceph's section and option
names. Use `global` for the whole cluster, a section such as `osd` for a
daemon type, or `"osd.0"` for one daemon. The module supplies addresses,
daemon data directories, BlueStore device paths and keyrings.

This and later role snippets show settings inside the service that their
first line names, or else inside the role's
`config = lib.mkIf cfg.enable { … }` block.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.settings = {
  osd.osd_memory_target = 4294967296;
  "osd.0".osd_max_backfills = 1;
  "osd.0".crush_location = "root=default host=storage-a";
};
```

Put a client's options whose values are secrets under
`idr.ceph.secretSettings`. Give `secret` to write the value into the
client's `ceph.conf`, or `secretFile` to write the path of the secret's
file.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.secretSettings."client.rgw.a" = {
  rgw_keystone_barbican_password.secret = {sopsFile = ./rgw.enc.json; key = "barbican";};
  rgw_keystone_admin_password_path.secretFile = {sopsFile = ./rgw.enc.json; key = "keystone";};
};
```

Use `idr.ceph.settings` for options that take effect at OSD creation.
For example, set BlueStore's `bluestore_min_alloc_size_ssd` under
`idr.ceph.settings.osd`. A new OSD reads the central configuration only
after creation.

Changing a daemon's startup settings restarts the affected daemons one at
a time across the cluster. Monitors and OSDs wait until Ceph says they
can stop. With fewer than three monitors, a monitor restarts without that
answer, and the cluster pauses until it is back. An OSD also restarts when
only pools with a `size` no larger than their `min_size` need it, such as
pools with one copy. Their data on that OSD is unavailable until it is back.
Managers and metadata servers can restart without a standby.
For an immediate manual restart, run
`systemctl restart ceph-<role-id>-osd-0.service` on the machine that runs
`osd.0`.

Before a major Ceph upgrade, prepare every filesystem, even one with a
single active metadata server and a standby. Follow Ceph's
[upgrade notes for metadata servers in non-cephadm clusters](https://docs.ceph.com/en/latest/releases/tentacle/#upgrading-non-cephadm-clusters).
Under `cluster.fs.<fs>.properties`, reduce `max_mds` to 1 if it is higher
and set `allow_standby_replay` to `false` if it is enabled. Deploy the
changes and wait until only one rank is active per filesystem. Use
`idr-ceph ceph-<role-id> ceph fs status` to identify the standbys. Remove
their IDs from the role's `daemons.autoMds`, or their entries from each
machine's `daemons.mds` for explicit placement. Keep the keys in
`cluster.auth` and deploy before upgrading. Add the standbys back and
deploy once each filesystem's active metadata server runs the new release.

To upgrade Ceph, deploy the new `idr.ceph.package` to all cluster machines.
Daemons restart one at a time across the cluster. Monitors restart first,
then managers, OSDs and metadata servers. Each daemon waits while any
daemon of an earlier kind in the cluster still runs a different build.
In the gateway role, set `idr.ceph-rgw.package` to the same Ceph release
as `idr.ceph.package`. In the NFS role, set `idr.ceph-nfs.package` to
NFS-Ganesha built against that release.
A RADOS gateway or NFS server restarts with the new package when you
deploy its machine. This restart is outside the cluster's rolling order.
For a new major release, deploy the gateway machines after all storage
daemons have restarted. If S3 must stay available, deploy one gateway
at a time.
Once every OSD runs the new release, the cluster automatically requires
that release (`require-osd-release`). After the upgrade, restore the
previous filesystem settings and deploy them.

Use `idr.ceph.cluster.config` for the monitors' central configuration.
A running daemon picks up options that Ceph can change at runtime. A value
in its local `ceph.conf` takes precedence. To check an option, run
`idr-ceph ceph-<role-id> ceph config help <option>`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.config.global.osd_pool_default_size = 3;
```

### Declared cluster state

Declare the running cluster's resources under `idr.ceph.cluster`. The
cluster corrects manual changes to managed resources and retries operations
that fail. If a deployment reaches only some machines, the
[declaration deployed last](../mesh/README.md#declarations) takes effect once
it reaches a ready monitor machine. Only a monitor with that declaration
can hold the lease to apply it. A changed key or dashboard certificate
also makes a newer declaration.

Use letters, digits and `._/:$-` for `cluster.config` section and option
names. Start each name with a letter or digit. The same rules apply to
pools, pool properties, CRUSH rules, erasure code profiles, filesystems,
subvolumes, RBD namespaces, RBD images and their snapshots. Write central
options with underscores, as in `osd_pool_default_size`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster = {
  mgr.modules = ["prometheus"];
  crush.rules.by-host = {root = "default"; failure_domain = "host";};
  erasure_code_profiles.ec21 = {k = 2; m = 1; crush-failure-domain = "host";};
  pools = {
    rbd = {
      application.rbd = {};
      properties = {size = 3; crush_rule = "by-host";};
      quota = {max_bytes = "100G"; max_objects = 100000;};
    };
    archive = {type = "erasure"; erasure_code_profile = "ec21";};
    fs_meta.properties.size = 3;
    fs_data.properties.size = 3;
  };
  fs.shared = {
    metadata_pool = "fs_meta";
    data_pools = ["fs_data"];
    properties.max_mds = 1;
    subvolume_groups.tenants.subvolumes.one = {
      size = "5G";
      namespace_isolated = true;
    };
  };
  rbd.rbd = {
    images.disk.size = "20G";
    namespaces.tenant.images.volume.size = "5G";
  };
};
```

Declare a replicated CRUSH rule under `cluster.crush.rules.<name>`. Set
`root` to the starting bucket and `failure_domain` to the kind of bucket
that may hold at most one replica. Set `device_class` to limit the rule to
one class of devices. Select the rule for a pool with `properties.crush_rule`.
To place OSDs in the CRUSH tree, set Ceph's `crush_location` in
`idr.ceph.settings.osd` or in a section for one OSD, such as
`idr.ceph.settings."osd.0"`.

To create a rule from an erasure code profile, set `erasure_code_profile`
to the profile's name. To specify placement directly, list CRUSH map
instructions in `steps`. A rule with `steps` defaults to `type = "replicated"`.
Set its `type` to `"erasure"` for an erasure-coded pool. Use `root`,
`failure_domain` and `device_class` only in the replicated form above.

Set `cluster.osds.<number>.device_class` to override the class Ceph detects
for an OSD. Here the first replica goes on an SSD and the rest on HDDs.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster = {
  osds."0".device_class = "ssd";
  crush.rules.coded.erasure_code_profile = "ec21";
  crush.rules.fast-first.steps = [
    "take default class ssd"
    "chooseleaf firstn 1 type host"
    "emit"
    "take default class hdd"
    "chooseleaf firstn -1 type host"
    "emit"
  ];
};
```

Declare erasure code profiles under `cluster.erasure_code_profiles.<name>`
using Ceph's profile keys and values. For an erasure-coded pool, set
`type = "erasure"` and name the profile in `erasure_code_profile`. Existing
rules and profiles keep their settings. Use a new name for different values.

Pool properties use the names from `ceph osd pool set`. A pool keeps the
type (`replicated` by default) and erasure code profile it had at creation.
Under `cluster.pools.<name>.quota`, set `max_bytes` to a size such as
`"100G"` or `max_objects` to an object count. A pool can have both limits.
Set a limit to `"unlimited"` to remove it. A limit that you leave out stays
as it is.
Declare each pool named in `cluster.rbd` in `cluster.pools` too.

Ceph makes some pools itself, such as the managers' `.mgr`. Set their
properties under `cluster.existing_pool_properties.<pool>`. For example, to
keep `.mgr` on the devices of one class:

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster = {
  crush.rules.replicated-ssd = {root = "default"; failure_domain = "host"; device_class = "ssd";};
  existing_pool_properties.".mgr".crush_rule = "replicated-ssd";
};
```

For CephFS, declare a metadata server, a metadata pool and at least one data
pool. The first data pool is the default. The metadata pool and default
data pool are fixed at creation. If either differs in the declaration,
the apply step fails and leaves the filesystem as it is. The module adds
further data pools and leaves them attached when omitted. Filesystem
properties use the names from `ceph fs set`.

Declare subvolumes under `cluster.fs.<fs>.subvolumes.<name>` or
`cluster.fs.<fs>.subvolume_groups.<group>.subvolumes.<name>`. Set `size`
for a quota, or `"unlimited"` to remove it. Set
`namespace_isolated = true` to give a new subvolume its own RADOS
namespace. A subvolume is at `/volumes/<group>/<name>`, or
`/volumes/_nogroup/<name>` without a group. See [Clients](#clients) for
access to a single subvolume.

Ceph joins the group and subvolume names with `_` in the RADOS namespace.
The module rejects isolated subvolumes of the same filesystem that share
a namespace. For example, `a_b/c` and `a/b_c` both use `fsvolumens__a_b_c`.

RBD image sizes take `M`, `G` or `T` (MiB, GiB or TiB). Increase `size` to
grow an image. A smaller declared size leaves the image intact and fails the
apply step. Set `features` when creating an image or leave it empty for
Ceph's defaults.

Declare `snapshots.<name>` on an RBD image. Ceph takes the snapshot once,
so populate a new image first if the snapshot should contain data. Set
`protected = true` to protect a snapshot from removal.

To clone a declared snapshot, set `parent.image` and `parent.snapshot` on
the new image. Include `parent.pool` if the source is in another pool and
`parent.namespace` if it is in a namespace. The parent applies at creation.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rbd.rbd.images = {
  disk = {size = "20G"; snapshots.base = {};};
  copy = {
    size = "20G";
    parent = {image = "disk"; snapshot = "base";};
  };
};
```

Under `cluster.fs.<fs>.snap_schedules`, name each directory by its path
from the CephFS root. For a subvolume, use `/volumes/<group>/<name>`.
List periods in hours (`h`), days (`d`), weeks (`w`), months (`M`) or years
(`y`). Use `repeat` with `start` for a specific start time in UTC.
Declaring a schedule enables the `snap_schedule` manager module.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.fs.shared.snap_schedules."/projects" = {
  schedules = ["1h" {repeat = "1d"; start = "2026-01-01T03:00:00";}];
  retention = {h = 24; d = 7;};
};
```

Here `retention` keeps 24 hourly and seven daily snapshots. Set `n` to
the number of most recent snapshots to keep.

Set `trash_purge_schedules` on an RBD pool or namespace to remove trashed
images whose retention time has expired. List intervals in days (`d`),
hours (`h`) or minutes (`m`). Use `interval` with `start_time` to set the
time of day.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rbd.rbd.trash_purge_schedules = [
  {interval = "1d"; start_time = "02:00:00";}
];
```

The same rules apply to resources removed from the declaration and to ones
created by hand outside it.

| Resource left out | What happens in the cluster |
|---|---|
| A cephx entity in `cluster.auth` or a client in `clients` | Ceph removes the entity, its key and its capabilities. |
| An option in `cluster.config` | Ceph unsets it. The capacity that an OSD measures for itself (`osd_mclock_max_capacity_iops_hdd` or `_ssd` in `osd.<n>`) stays while the cluster has the OSD, unless a wider section that applies to the OSD, such as `osd` or `osd/class:ssd`, declares the option. A section for a location, such as `osd/host:a`, counts as applying to every OSD: to set the capacity on one host alone, declare it in the `osd.<n>` sections of its OSDs. So does a value that was declared for a single OSD: remove it with `ceph config rm osd.<n> <option>`. |
| A manager module | Ceph disables it unless it is always on. |
| A dashboard user | The dashboard removes omitted users only while at least one user is declared. |
| A monitor in `mons` | It leaves the monitor map when the remaining monitors can keep quorum. See [Monitors](#monitors). |
| A CephFS filesystem | Ceph refuses client sessions and takes the filesystem down. Declaring it again brings it back with its data. |
| A CephFS subvolume group or subvolume | The group or subvolume stays with its data. |
| A CRUSH rule or erasure code profile | The cluster keeps it. |
| A quota | The cluster leaves the quota as it is. |
| A CephFS snapshot schedule or its retention rule | Ceph removes it while `snap_schedule` is enabled. Existing snapshots stay. |
| An RBD trash purge or mirror snapshot schedule | Ceph removes it unless it is cluster-wide. Existing snapshots stay. |
| A gateway realm, zone group or zone | The cluster keeps it. |
| A gateway user | Ceph suspends the user and removes its S3 keys. Declaring the user again restores access to its buckets and objects with the declared keys. |
| A gateway account | The account stays. |
| A gateway role | Within each account, the gateway removes omitted roles only if a role is still declared there. The same rule applies to roles outside accounts. |
| A managed policy on an account user | The gateway detaches the policy from the user. |
| An inline policy on a declared role | The gateway deletes the policy from the role. |
| A gateway bucket | The gateway keeps the bucket, its objects and its policy. |
| A peer in a pool's or filesystem's `mirroring.peers` | Ceph removes the peer from that pool or filesystem. |
| A directory in a filesystem's `mirroring.directories` | Ceph stops copying its snapshots. Both clusters keep the directory and its snapshots. |
| An image's `mirroring` | The image keeps mirroring. |
| The `mirroring` block of a pool | The pool keeps its mode and peers, and its images keep mirroring. Its mirror snapshot schedules are removed, so the other cluster gets no new snapshots: keep the block while the pool mirrors. |
| The `mirroring` block of a filesystem | The filesystem keeps its peers and directories. Once no filesystem declares `mirroring`, Ceph disables the `mirroring` manager module. |
| An RBD snapshot | The cluster keeps it. |
| A pool, RBD image, RBD namespace or OSD | The cluster keeps the pool, image, namespace or OSD slot. Omitting a pool or image leaves access through existing client capabilities intact. |

Delete retained data explicitly. For example, once a pool is undeclared, you
can delete it with
`idr-ceph ceph-<role-id> ceph osd pool rm old old --yes-i-really-really-mean-it`
if the monitors allow pool deletion (`mon_allow_pool_delete`).

### Disks

#### Identical storage VMs

Add one bootstrap key to the storage role on the monitors and storage
VMs. Each VM gets its own persistent mesh instance name. OSDs use it as
their CRUSH host unless the machine also runs numbered OSDs or you set
placement explicitly. Ceph assigns each disk a number. The VM generates
its cephx key and keeps it in the service's state directory.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service with the other cluster.auth entries
idr.ceph.cluster.auth."client.bootstrap-osd".key = cephxKey ./bootstrap-osd.enc.json;
```

```nix
# nix/machine/storage/configuration.nix on a machine with /persist
idr.roles.${top.self.idr.meta.roles.storage.name} = {
  enable = true;
  dataDir = {
    path = "/persist/ceph-${top.self.idr.meta.roles.storage.id}";
    requiredMount = "/persist";
  };
  daemons.autoOsd.data.device = "/dev/vdb";
};
```

Start more copies with fresh machine state and a blank disk at the same
path. Give each additional disk on a VM its own slot like `data`.
Keep the slot names, mesh identity, service state and disks together
across reboots. Leave these OSDs out of `cluster.osds` and `cluster.auth`.
Use numbered OSDs for LUKS or separate DB and WAL devices.

Retire a VM manually. Find its OSD numbers with
`idr-ceph ceph-<role-id> ceph osd tree` on a monitor. For each number, mark
it out with `idr-ceph ceph-<role-id> ceph osd out <number>` and wait for
`idr-ceph ceph-<role-id> ceph osd safe-to-destroy <number>` to succeed.
Stop the VM before purging each OSD as below. A temporary outage needs
no retirement.

#### Numbered OSDs

To add an OSD, set `idr.ceph.cluster.auth."osd.<number>".key` in the
storage role. On the machine that owns the disk, set the role's
`daemons.osd."<number>".device`. The OSD UUID defaults to one derived from
the cluster FSID and the OSD number. You can set it explicitly in
`cluster.osds."<number>".uuid`.

At startup the module reuses a complete BlueStore device with this OSD's
UUID and retries an unfinished format for the same OSD. For a fresh OSD,
supply a device without BlueStore labels or recognized filesystem or
partition-table signatures. Clear those before reusing a retired disk.

For an unencrypted OSD, you can declare dedicated blank devices for
RocksDB (`db`) or its write-ahead log (`wal`). Declared for an OSD that
already exists, the device is attached when the OSD restarts in its turn.
Taking such a device away again is done with Ceph's own tools.

Each device can be an LVM logical volume, such as `/dev/vg1/osd0`. An OSD
whose volume was extended takes the added space when it restarts.

For encryption at rest, put a secret containing random key material in
`encryption.key`.
The module creates LUKS on a blank `device` and uses that key to reopen it.
An encrypted OSD must keep its DB and WAL on the main device.

```nix
# nix/machine/storage-b/configuration.nix, in idr.roles.${top.self.idr.meta.roles.storage.name}
daemons.osd."3" = {
  device = "/dev/disk/by-id/nvme-example-d";
  encryption.key = {
    sopsFile = ./osd-3-luks.enc.json;
    key = "key";
    generate.random = {};
    rotate = null;
  };
};
```

To rotate the LUKS key, update the storage role's `daemons.osd."3"` on
`storage-b`. Set `encryption.key` to the new secret and
`encryption.previousKey` to the old one. Deploy the change. The OSD
restarts in its turn and the new key replaces the old one on the volume.
Remove `encryption.previousKey` after that restart.
Removing it does not trigger another OSD restart.

A declared OSD with `out = false` (the default) is marked in when it is
up. The cluster reverses a manual `ceph osd out` for such an OSD.
To drain OSD 3, declare it out and deploy the change. The cluster moves
its data to other OSDs.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.osds."3".out = true;
```

Check whether OSD 3 is safe to remove.

```console
# idr-ceph ceph-<role-id> ceph osd safe-to-destroy 3
```

When the command succeeds, remove `daemons.osd."3"` on the machine.
An encrypted OSD closes its LUKS volume when it stops. Once you remove
its daemon, the disk is free.
Remove `cluster.auth."osd.3"` and `cluster.osds."3"` in the storage role.
The slot stays in the cluster until you purge it.
With the daemon stopped, run
`idr-ceph ceph-<role-id> ceph osd purge 3 --yes-i-really-mean-it`.

To replace a failed disk, keep the OSD number, UUID and cephx key. Point
`device` at the blank replacement, updating the path if its disk ID changed.
Before the new disk's OSD starts, remove the capacity that the OSD measured
on the old one, unless `cluster.config` declares it for this OSD:
`idr-ceph ceph-<role-id> ceph config rm osd.3 osd_mclock_max_capacity_iops_ssd`,
or `_hdd` for a rotational disk. The OSD then measures the new disk at its start.
If you marked the slot as destroyed with `ceph osd destroy`, the OSD
declared with that number reuses it.
Any separate `db` and `wal` devices must also be blank when the main device
is blank. The daemon creates the OSD again and Ceph can recover its data
from the surviving copies. Check recovery with
`idr-ceph ceph-<role-id> ceph status`.

### Monitors

#### Identical control VMs

For a new cluster, use the storage role above with one manager key per
ID in `mons`. With `["a" "b" "c"]`, add the third key to the role.
For CephFS, give each metadata server its own key as well. The role
above already declares `mds.a`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.auth = {
  "mgr.c".key = cephxKey ./mgr-c.enc.json;
  "mds.b".key = cephxKey ./mds-b.enc.json;
  "mds.c".key = cephxKey ./mds-c.enc.json;
};
```

Start three VMs with this same configuration and fresh persistent
storage on each. Each claims one ID for both daemons. The monitors
form quorum once all three have published their addresses. One manager
becomes active and the others are standbys.

```nix
# nix/machine/control/configuration.nix on a machine with /persist
idr.roles.${top.self.idr.meta.roles.storage.name} = {
  enable = true;
  dataDir = {
    path = "/persist/ceph-${top.self.idr.meta.roles.storage.id}";
    requiredMount = "/persist";
  };
  daemons.autoControl = true;
  daemons.autoMds = ["a" "b" "c"]; # For CephFS
};
```

For CephFS, set `autoMds` to the same list of monitor IDs on every
control VM. A VM runs a metadata server if its monitor's ID is on the
list. Ceph assigns active ranks and keeps the other servers on standby.
To add or retire a metadata server, change the list and its entry in
`cluster.auth`. Remove the ID from `autoMds` when retiring its monitor.

Use automatic placement for all monitors and managers in the cluster.
Leave `autoControl` off on storage-only VMs. To run both on one VM,
also set `daemons.autoOsd.data.device` and supply the
[OSD bootstrap key](#identical-storage-vms).

Keep the [mesh instance name](../mesh/README.md#named-instances) and the
service state together. The assignment survives an outage. To move the
instance, stop the original before moving both to the new VM.
`journalctl -u ceph-<role-id>-roll` shows the assigned ID.

To grow the control group or replace a lost VM, add a fresh ID to
`mons` and its manager key to `cluster.auth`. Start another copy and
check `idr-ceph ceph-<role-id> ceph quorum_status` before retiring an old
member. Follow the [removal procedure](#removing-a-monitor), then disable
`autoControl` on the retired VM or shut it down, and remove its manager
key from the role. Its ID stays reserved.

#### Explicit placement

To add a monitor, put its ID in `idr.ceph.mons` in the storage role and in
the role's `daemons.mon` on its machine. It discovers and joins the cluster
over the mesh.

Keep each monitor ID on its machine. To move a monitor, add one with a new
ID on the new machine. Once it joins quorum, remove the old ID.

#### Removing a monitor

To remove a monitor, drop its ID from `mons`. In a map of three or more,
the module stops the monitor once Ceph reports that it is safe
(`mon ok-to-stop`), then removes it from the map while the remaining
monitors have quorum. For explicit placement, remove the `daemons.mon`
entry once the ID has left the map. A monitor omitted from `mons` stays
down on subsequent starts.

With two monitors, both must be running and in quorum for one to leave the
map. Stopping either daemon while the map contains both IDs costs the
cluster quorum. Check membership with
`idr-ceph ceph-<role-id> ceph mon dump`.

### Clients

In the storage role, declare a client for each service that uses Ceph.
Its entity defaults to `client.<name>`. Use the service's mesh ID, a PSK
shared with the cluster and a cephx key with capabilities for the resources
it needs. Supply both the PSK and the key as secret sources so the generated
client module can install them on the service's machine. The mesh refuses
connections to ports outside a peer's `inbound`. The cluster service opens
its monitor and daemon ports to its own instances and declared clients
automatically.

```nix
# nix/role/app/flake-module.nix
idr.meta.roles.app.appId = "a1a1a1a1a1a1";
```

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.clients.app = {
  meshId = top.self.idr.meta.roles.app.appId;
  psk = {sopsFile = ./app-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  key = cephxKey ./app.enc.json;
  caps = {
    mon = "allow r, profile rbd";
    osd = "profile rbd pool=rbd, allow rw tag cephfs data=shared";
    mds = "allow rw fsname=shared";
  };
};
```

In the application role, import the generated client module into the
application's existing service. Take the module from any machine that
enables the storage role. Set `idr.mesh.id` to the client's `meshId`.

```nix
# nix/role/app/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.app;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."app-${meta.id}" = {
      imports = [
        # ... application imports
        top.self.nixosConfigurations.storage-a.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.app.module
      ];
      idr.mesh.id = meta.appId;
    };
  };
}
```

```nix
# nix/machine/app-a/configuration.nix
idr.roles.${top.self.idr.meta.roles.app.name}.enable = true;
```

Ceph libraries and commands in the service's main unit get `CEPH_CONF` for
the configuration path and `CEPH_ARGS` for `--name client.app`. The client
configuration includes the monitor addresses and points to the keyring.
For additional units, take `conf`, `entity` and `keyring` from
`config.idr.ceph-client.app` inside the service module. Use `keyring.path`
for the file and `keyring.group` for read access.

Kernel RBD maps (`idr.ceph-client.<name>.rbd.maps`) and CephFS mounts
(`idr.ceph-client.<name>.mounts`) require Linux 7.0 or later, or 6.18.66 or
later in the 6.18 series, on the machines that run the service. On machines
with ZFS, choose a kernel that the ZFS package supports.
`pkgs.linuxPackages_latest` can be too new. Set both packages in the
application role alongside the `app` service.

```nix
# nix/role/app/nixos-module.nix
boot.kernelPackages = pkgs.linuxPackages_6_18;
boot.zfs.package = pkgs.zfs_2_4;
```

In the app role's `app` service, use `<pool>/<image>` or
`<pool>/<namespace>/<image>` as the image name in `rbd.maps`.
Set the map's `options` for kernel RBD options. On one machine, an image
or a snapshot is mapped by one service: a second one's start is refused.
An image and its snapshot count separately. For data that services share,
use a CephFS mount.
Add `mount` to mount a filesystem on the image, with its own mount options.
Use `<pool>/<image>@<snapshot>` to map a snapshot as a read-only device.
To read its filesystem, mount a [clone](#declared-cluster-state) of it.
For CephFS, the attribute name under `mounts` is the host mount point.
The client registers both kinds of filesystem as
[mount providers](../systemd/README.md#mount-providers).
Set `fs` to the filesystem name. For an ordinary directory, set
`directory` to an existing path in that filesystem (default `/`).

Mapping an RBD image or mounting CephFS marks the cluster as a
[deployment dependency](../mesh/README.md#health-checks-and-rolling-restarts)
by default. The application still starts only with its devices and mounts.

Mount an image's filesystem or a CephFS directory outside any `StateDirectory`
of a `DynamicUser` service. Use a mount point under `/srv/<name>-<role-id>`
or `/mnt/<name>-<role-id>`. If the service's sandbox restricts writes there,
add the mount point to its `ReadWritePaths`.

```nix
# nix/role/app/nixos-module.nix, in the app service
idr.ceph-client.app = {
  rbd.maps."rbd/tenant/volume".options = ["osd_request_timeout=120"];
  rbd.maps."rbd/disk".mount = {
    path = "/srv/app-${meta.id}/disk";
    fsType = "ext4";
    options = ["noatime"];
  };
  mounts."/srv/app-${meta.id}/shared".fs = "shared";
};
```

Root owns the top directory of a filesystem the module creates. Give the
service its own directory there. In the app role, apply the tmpfiles rule
at service start, after the image is mounted. Disable `DynamicUser` and run
the service with the same numeric UID and GID on every machine that may
mount the image.

```nix
# nix/role/app/nixos-module.nix
systemd.tmpfiles.rules = ["d /srv/app-${meta.id}/disk/data 0750 app-${meta.id} app-${meta.id} -"];
```

```nix
# nix/role/app/nixos-module.nix, in the app service
# Here config is the machine's configuration.
systemd.service.serviceConfig.ExecStartPre = lib.mkAfter [
  "+${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=/srv/app-${meta.id}/disk/data"
];
```

Without `mount`, the service's user can read and write the block device.
It appears under `config.idr.ceph-client.app.rbd.directory`
at the same relative path as the map name. A mounted image needs the
`exclusive-lock` feature, included in Ceph's defaults. The module maps it
exclusively, so a replica on another machine waits for it. It mounts an
existing filesystem of the requested type, formats an image with no
recognized signature, and refuses a different filesystem or partition table.
Choose `ext4` (default) or `xfs`. The service starts only once its block
devices and mount points are present.

The client sets a CephFS directory's quota at mount time. Under the mount's
`quota`, set `max_bytes` in `M`, `G` or `T`, `max_files` for the number of
files and directories, or both, and `"unlimited"` to remove a limit.
Give the client the `p` flag in its MDS capability, as in
`mds = "allow rwp fsname=shared"`. To enforce a limit the client cannot
change, set the subvolume's `size` in the storage role and mount it with a
client that lacks `p`.

```nix
# nix/role/app/nixos-module.nix, in the app service
idr.ceph-client.app.mounts."/srv/app-${meta.id}/shared" = {
  fs = "shared";
  quota = {max_bytes = "100G"; max_files = 100000;};
};
```

RBD images stay mapped and CephFS filesystems stay mounted across the
service's own restarts. Stopping the service unmaps its images and unmounts
its filesystems. The service can then use the images on another machine.

When the cluster becomes unreachable, kernel I/O can block indefinitely.
The example's `osd_request_timeout=120` lets outstanding OSD requests on
that map time out after 120 seconds. Writes can then fail during any
outage that exceeds the timeout.

#### One RBD image per instance

To give each replica its own disk, set `perInstanceSize` on a map in the
application role. Declare the pool and any namespace in the storage role
and give the client the RBD capabilities above. Leave the individual
images out of `cluster.rbd`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rbd.rbd.namespaces.replicas = {};
```

```nix
# nix/role/app/nixos-module.nix, in the app service
idr.ceph-client.app.rbd.maps."rbd/replicas/data" = {
  perInstanceSize = "20G";
  mount.path = "/srv/app-${meta.id}/disk";
  mount.fsType = "ext4";
};
```

Start more VMs with the same configuration and fresh local state.
Each creates `rbd/replicas/idr-<mesh-id>.<instance-name>.data` and maps
it exclusively. The size applies at creation. Without `mount`, the
device appears at `rbd/replicas/data` under the client's `rbd.directory`.

Keep the [mesh name](../mesh/README.md#named-instances) and its adjacent
`.rbd-*.json` files on persistent storage outside the mapped disks.
With an explicit name, the records are under `/var/lib/idr-mesh-names`
beside the default name location. For a replacement VM, stop the old
writer and move these files together before starting the replacement.
To retire a replica, stop it and remove its image manually once its
data is no longer needed. Stopping the service only detaches the disk.

#### CephFS subvolumes

To isolate tenants on CephFS, give each client access only to its own
subvolume. Restrict its MDS capability to `/volumes/<group>/<name>`, or
`/volumes/_nogroup/<name>` without a group. Restrict its OSD capability
to the data pool and namespace. An isolated subvolume in a group uses
the RADOS namespace `fsvolumens__<group>_<name>`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.clients.one.caps = {
  mon = "allow r";
  mds = "allow rw fsname=shared path=/volumes/tenants/one";
  osd = "allow rw pool=fs_data namespace=fsvolumens__tenants_one";
};
```

In the app role's `config` block, import the tenant's client module into
its service. Set `subvolume.name` to the subvolume's name. Omit
`subvolume.group` if it has no group. The service sees the subvolume's
data directly at the mount point.

```nix
# nix/role/app/nixos-module.nix
system.services."one-${meta.id}" = {
  imports = [
    top.self.nixosConfigurations.storage-a.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.one.module
  ];
  # ... tenant service's mesh ID and application settings
  idr.ceph-client.one.mounts."/srv/one-${meta.id}/shared" = {
    fs = "shared";
    subvolume = {group = "tenants"; name = "one";};
  };
};
```

When a service with kernel mounts or maps stops, the host flushes pending
writes before detaching them. It waits up to two minutes per filesystem
and up to four minutes in all per service, including when the service
stops for a key rotation.

A service needs its client's cluster access to unmount filesystems and
unmap images when it stops for removal. Removing its `idr.ceph.clients`
entry while it still has kernel attachments can strand dirty writes in the
kernel until the host reboots.

### RADOS gateways

Declare a client for the gateway with an entity named `client.rgw.<id>`.
The gateway listens on port 80 by default. For another port or other frontend
options, set Ceph's `rgw_frontends` in `settings."client.rgw.<id>"`, or
once for all gateways in `settings.client` or `settings.global`. The
gateway's own section wins, then `client`. The
read-only `config.idr.ceph-rgw.port` gives the port to use. The gateway
restarts when the `global`, `client` or gateway entity section changes.
Declare S3 users under `cluster.rgw.users`. For a tenant's user, use
`cluster.rgw.users."<tenant>$<user>"`. Under `keys`, give each access key
its secret source. Each user gets exactly its declared S3 keys.

Set `user_quota` for all of a user's buckets together and `bucket_quota`
for each bucket. Each quota takes `max_size`, `max_objects` or both.
The gateway enables each declared quota. Set a limit to `"unlimited"` to
remove it.

```nix
# nix/role/gateway/flake-module.nix
idr.meta.roles.gateway.s3Id = "b5b5b5b5b5b5";
```

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph = {
  clients.rgw-a = {
    entity = "client.rgw.a";
    meshId = top.self.idr.meta.roles.gateway.s3Id;
    psk = {sopsFile = ./rgw-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    key = cephxKey ./rgw-a.enc.json;
    caps = {mon = "allow rw"; osd = "allow rwx";};
  };
  cluster.rgw.users."acme$example" = {
    display_name = "Example";
    user_quota.max_size = "100G";
    bucket_quota.max_objects = 10000;
    keys.AKIAEXAMPLE000000001 = {sopsFile = ./example-s3.enc.json; key = "secret";};
  };
};
```

To declare a realm, name both its zone group and its zone. Without
`cluster.rgw.realm`, gateways keep their current zone. This example adds
the `cold` placement target to the zone group and sets its pools in the zone.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  realm = "storage";
  zonegroup = {
    name = "main";
    settings.placement_targets = [
      {name = "cold"; tags = []; storage_classes = ["STANDARD"];}
    ];
  };
  zone = {
    name = "main-a";
    settings.placement_pools = [
      {
        key = "cold";
        val = {
          index_pool = "main-a.rgw.cold.index";
          data_extra_pool = "main-a.rgw.cold.non-ec";
          storage_classes.STANDARD.data_pool = "main-a.rgw.cold.data";
        };
      }
    ];
  };
};
```

The cluster uses the declared names for the realm, zone group and zone.
A zone group and zone created by a gateway as `default` take the declared
names and keep their pools. Rename a declared zone group or zone by hand.
The module sets `rgw_realm`, `rgw_zonegroup` and `rgw_zone`
for each gateway so it serves the declared zone.
Declaring `cluster.rgw.realm` restarts running gateways with the realm,
zone group and zone names. They serve requests again once the cluster has
the realm, usually within a minute of deployment.

For `zonegroup.settings` and `zone.settings`, use the field names and values
that `radosgw-admin zonegroup get` and `radosgw-admin zone get` print.
The module merges fields one by one. Omitted fields stay in place.
In lists of entries with a `key`, `name` or `id`, it merges entries one by
one and keeps omitted entries. An empty list sets nothing. A non-empty
list of plain values, such as `storage_classes`, replaces the whole list.
Name every value you want to keep, in any order.

Use these settings to add or change placement targets and pools.
Entries you drop from either list stay in the cluster. An empty list keeps them all.
To remove an entry, use `idr-ceph <service> radosgw-admin`.

If the gateway does not keep a value as declared, the apply step fails.
It names the affected zone group or zone and commits nothing. Otherwise
the module commits changes as the realm's current period.

For a second zone in another cluster, see
[Gateway multisite](#gateway-multisite).

In the gateway role, import the gateway and client modules into a separate
mesh service. Set `idr.ceph-rgw.client` to the name used in `idr.ceph.clients`.
The gateway opens its port to the cluster service for declared buckets.
By default, the gateway treats the Ceph cluster as a
[deployment dependency](../mesh/README.md#health-checks-and-rolling-restarts).
The unit can be active while it waits for monitors or OSDs. The mesh
sends traffic once the gateway listens on its configured port.
For an S3 application, select a declared user, key and
[bucket](#gateway-accounts-roles-and-buckets) in `idr.ceph-rgw.clients`.
Choose the owner or another user in the same tenant with access to the bucket.
The gateway grants the application's mesh ID access to its S3 port.
The application gets all the permissions of that user. Choosing a bucket
does not restrict the key to it or change any bucket policy.

```nix
# nix/role/gateway/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.gateway;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."s3-${meta.id}" = {
      imports = [
        top.inputs.idr.modules.service.ceph-rgw
        top.self.nixosConfigurations.storage-a.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.rgw-a.module
      ];
      idr.mesh.id = meta.s3Id;
      idr.ceph-rgw.client = "rgw-a";
      idr.ceph-rgw.clients.app = {
        meshId = top.self.idr.meta.roles.app.appId;
        psk = {sopsFile = ./app-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        user = "acme$example";
        accessKey = "AKIAEXAMPLE000000001";
        bucket = "published";
      };
    };
  };
}
```

```nix
# nix/machine/gateway-a/configuration.nix
idr.roles.${top.self.idr.meta.roles.gateway.name}.enable = true;
```

Import the client in the application. Include its machines among the
recipients of the S3 key and the peer PSK. The gateway needs the PSK
alone. By default, the application treats the gateway as a
[deployment dependency](../mesh/README.md#health-checks-and-rolling-restarts)
that any ready instance satisfies.
This application reads the key from `$CREDENTIALS_DIRECTORY/s3-key`.

```nix
# nix/role/app/nixos-module.nix, in the role's let
s3 = config.system.services."app-${meta.id}".idr.ceph-rgw-client.app;

# In the app service
imports = [
  # ... application imports
  top.inputs.idr.modules.service.preset
  top.inputs.idr.modules.service.mesh
  top.self.nixosConfigurations.gateway-a.config.system.services."s3-${top.self.idr.meta.roles.gateway.id}".idr.ceph-rgw.clients.app.module
];
# ... application's process
systemd.service = {
  environment = {
    AWS_ENDPOINT_URL = s3.endpoint;
    AWS_ACCESS_KEY_ID = s3.accessKey;
    APP_BUCKET = s3.bucket;
  };
  serviceConfig.LoadCredential = "s3-key:${s3.secretKey.path}";
};
```

Use `s3.address` for a host and port without the URL scheme. The gateway
selects the first plain port, or the first TLS port if it serves only
HTTPS. The client restarts on a changed secret key. For an application
reading `s3.secretKey.path` directly, set `idr.ceph-rgw-client.app.onChange`
to `"reload"` if it rereads the file on reload, or `"none"` if it reads
the file at each use.

Set `rotate = null` on generated S3 keys used by clients.
To rotate a key while serving requests, first deploy a second key on the
same user. Once the gateway accepts it, change the client's `accessKey`
and deploy the applications. Retire the old key from the user once every
replica reads its objects with the new key.

For public access, route requests through an
[Envoy ingress](../envoy/README.md#gateways).

### Gateway accounts, roles and buckets

Declare each account under `cluster.rgw.accounts.<name>`. Give it a
permanent S3 `id` of `RGW` followed by 17 digits. Optionally set `email`
and any of the account's `limits` (`max_users`, `max_roles`, `max_groups`,
`max_access_keys`, `max_buckets`).

Set `users.<uid>.account` to the account name. An account user stays in
that account. Use a UID without a tenant and a `display_name` containing
only letters, digits and `_+=,.@-`. Set `account_root = true` for the
root user. Only account users take `managed_policies`. List each policy by
its ARN.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  accounts.team = {
    id = "RGW11111111111111111";
    limits.max_users = 10;
  };
  users.owner = {
    account = "team";
    account_root = true;
    keys.AKIAEXAMPLE000000002 = {sopsFile = ./owner-s3.enc.json; key = "secret";};
  };
  users.worker = {
    account = "team";
    managed_policies = ["arn:aws:iam::aws:policy/AmazonS3ReadOnlyAccess"];
    keys.AKIAEXAMPLE000000003 = {sopsFile = ./worker-s3.enc.json; key = "secret";};
  };
};
```

Declare a role under `cluster.rgw.roles.<key>`. Its `name` defaults to the
key and its `account` is optional. Set `assume_role_policy` to specify who
can assume the role. Declare its inline policies by name under `policies`.
The `path` applies at creation (default `/`). Set `max_session_duration`
in seconds.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw.roles.reader = {
  account = "team";
  assume_role_policy = {
    Version = "2012-10-17";
    Statement = [{
      Effect = "Allow";
      Principal.AWS = ["arn:aws:iam::RGW11111111111111111:user/worker"];
      Action = ["sts:AssumeRole"];
    }];
  };
  policies.objects = {
    Version = "2012-10-17";
    Statement = [
      {Effect = "Allow"; Action = ["s3:GetObject"]; Resource = ["arn:aws:s3:::*"];}
    ];
  };
};
```

Once you declare a role in an account, declare every role to keep in that
account. The same rule applies to roles outside accounts once you declare
one without `account`.

Set `cluster.rgw.endpoint` to the mesh URL of one of the cluster's S3
gateways. The monitor machines create buckets there. Under
`cluster.rgw.buckets`, set each bucket's `owner` to a declared user with an
S3 key. This user creates new buckets, and existing buckets keep their owners
if you change `owner`. Use 3 to 63 lowercase letters, digits, dots or hyphens
for the bucket name. Start and end with a letter or digit.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  buckets.published = {
    owner = "acme$example";
    versioning = true;
    policy = {
      Version = "2012-10-17";
      Statement = [{
        Effect = "Allow";
        Principal = "*";
        Action = ["s3:GetObject"];
        Resource = ["arn:aws:s3:::published/*"];
      }];
    };
  };
};
```

Set `versioning = true` to keep object versions or `false` to suspend
versioning once enabled. Omit `versioning` to keep the current setting.
Omit `policy` to give the declared bucket no policy.

### Gateway multisite

Give both clusters the same `cluster.rgw.realm` and `zonegroup.name`.
Give each its own `zone.name` and list its gateways' URLs in `zone.endpoints`.
Declare users, accounts, roles, buckets and `zonegroup.settings` only on
the master zone's cluster. The other zone syncs them from the master.

Use `idr.ceph-rgw.clients` on gateways in the master zone. For a secondary
zone, peer the application with its gateway explicitly. On the gateway,
list its TCP port in `idr.mesh.peers.<applicationId>.inbound`.
Give the application its key from the master cluster's
`cluster.rgw.users.<uid>.keys.<accessKey>`.

On the master, declare a user with `system = true`. Use that user's S3
access key and secret as `zone.system_key` in both clusters.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = let
  secret = {sopsFile = ./sync-s3.enc.json; key = "secret"; generate.random = {}; rotate = null;};
in {
  realm = "storage";
  zonegroup.name = "main";
  zone.name = "main-a";
  zone.endpoints = ["http://${top.self.idr.meta.roles.gateway.s3Id}.mesh"];
  zone.system_key = {access_key = "AKIAEXAMPLESYNC00001"; secret_key = secret;};
  users.sync = {
    system = true;
    keys.AKIAEXAMPLESYNC00001 = secret;
  };
};
```

In the other cluster, set `cluster.rgw.master` to the master gateway's URL.
Peer the cluster service with that gateway so it can pull the realm and
join the zone group.

```nix
# nix/role/gateway-b/flake-module.nix
idr.meta.roles.gateway-b.s3Id = "e5e5e5e5e5e5";
```

```nix
# nix/role/storage-b/nixos-module.nix, in the ceph-b service
# Here roles is top.self.idr.meta.roles.
idr.mesh.peers.${roles.gateway.s3Id}.psk = {sopsFile = ./sync-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
idr.ceph.cluster.rgw = {
  realm = "storage";
  zonegroup.name = "main";
  zone.name = "main-b";
  zone.endpoints = ["http://${roles.gateway-b.s3Id}.mesh"];
  zone.system_key = {
    access_key = "AKIAEXAMPLESYNC00001";
    secret_key =
      top.self.nixosConfigurations.storage-a.config.system.services."ceph-${roles.storage.id}".idr.ceph.cluster.rgw.users.sync.keys.AKIAEXAMPLESYNC00001;
  };
  master = "http://${roles.gateway.s3Id}.mesh";
};
```

Peer the gateways across zones. On each gateway, list its TCP port
(`config.idr.ceph-rgw.port`) in `inbound` for each gateway in the other
zone. On the master gateway, also list that port for the other cluster
service (`ceph-b` in this example).

### NFS

Give NFS-Ganesha a client with access to the filesystem it exports.

```nix
# nix/role/nfs/flake-module.nix
idr.meta.roles.nfs.nfsId = "d4d4d4d4d4d4";
```

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.clients.nfs-a = {
  meshId = top.self.idr.meta.roles.nfs.nfsId;
  psk = {sopsFile = ./nfs-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  key = cephxKey ./nfs-a.enc.json;
  caps = {
    mon = "allow r";
    osd = "allow rw tag cephfs data=shared";
    mds = "allow rw fsname=shared";
  };
};
```

In the NFS role, give each server a dedicated system user and group and
pass their names as `idr.ceph-nfs.user` and `idr.ceph-nfs.group`. Import
the NFS and client modules into a mesh service. Write
`idr.ceph-nfs.settings` as `ganesha.conf` blocks, with repeated blocks such
as `EXPORT` in a list. Set the Ceph FSAL's `User_Id` to the client ID
without the `client.` prefix. Peer the NFS service with each service that
mounts its exports. On the NFS service, list TCP port 2049 in each such
peer's `inbound`.

```nix
# nix/role/nfs/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.nfs;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.privateGroups = [{name = "exports-${meta.id}"; user = "ganesha-${meta.id}"; owner = "NFS server";}];
    users.users."ganesha-${meta.id}" = {
      isSystemUser = true;
      group = "exports-${meta.id}";
    };
    system.services."nfs-${meta.id}" = {
      imports = [
        top.inputs.idr.modules.service.ceph-nfs
        top.self.nixosConfigurations.storage-a.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.nfs-a.module
      ];
      idr.mesh.id = meta.nfsId;
      idr.mesh.peers.${top.self.idr.meta.roles.app.appId} = {
        psk = {sopsFile = ./app-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        inbound.nfs = {proto = "tcp"; port = 2049;};
      };
      idr.ceph-nfs = {
        user = "ganesha-${meta.id}";
        group = "exports-${meta.id}";
        client = "nfs-a";
        settings.EXPORT = [
          {
            Export_ID = 1;
            Path = "/";
            Pseudo = "/shared";
            Access_Type = "RW";
            FSAL = {Name = "CEPH"; Filesystem = "shared"; User_Id = "nfs-a";};
          }
        ];
      };
    };
  };
}
```

```nix
# nix/machine/files-a/configuration.nix
idr.roles.${top.self.idr.meta.roles.nfs.name}.enable = true;
```

Give a sensitive parameter in `idr.ceph-nfs.settings` a single-line
[secret](../secrets/README.md). For example, in the `FSAL` block of an
RGW export, keep `Access_Key_Id` in Nix and set `Secret_Access_Key` to the
key that the storage role declares for the S3 user, which is
`idr.ceph.cluster.rgw.users."acme$example".keys.AKIAEXAMPLE000000001` in
the configuration of its Ceph service.

The server waits until its client can list the named CephFS filesystems.
Changes to `idr.ceph-nfs.settings`, including its secrets, restart the
server. So do changes to its `global`, `client` or entity section in
`idr.ceph.settings`.
In this example the peer mounts `<id>.mesh:/shared`, with the mesh ID of the
NFS service, over NFSv4. To serve other hosts,
[publish the port](../network/README.md#publish-ports).

At startup systemd gives the server's user and group ownership of its
recovery directory at `/var/lib/idr-ceph-nfs-nfs-<role-id>`.
Keep this directory across reboots so clients can reclaim their locks when
the server's machine restarts.
See [persistent data](../preset/README.md#persistent-data).

### Mirroring

In the storage role, declare the cluster that the mirror connects to as
`idr.ceph.peers.<site>`, with its `meshId`, `fsid` and `mons`. The other
cluster declares the connecting cluster in `idr.ceph.clients`, using the
connecting cluster's mesh ID. Give the peer and client the same cephx
`entity` and `key`. Both cluster services share one mesh PSK.

Run `rbd-mirror` on the cluster that receives images and `cephfs-mirror`
on the cluster that sends snapshots. On the daemon's machine, set the
storage role's `daemons.rbd-mirror.a = {}` or `daemons.cephfs-mirror.a = {}`.
Declare its key in `cluster.auth` as `client.rbd-mirror.a` or
`client.cephfs-mirror.a`. Both daemons get default capabilities.

The examples use `storage-a` and `storage-b` as machines of the two
clusters. Both roles use `cephxKey` from the [cluster example](#configure-the-cluster).

```nix
# nix/role/storage-b/flake-module.nix
idr.meta.roles.storage-b.cephBId = "d0d0d0d0d0d0";
```

For RBD, declare the pool on both clusters. On the sending cluster,
enable the pool's `mirroring` and give the receiver a client. In the
default `image` mode, set `mirroring` to `"snapshot"` or `"journal"` on
each image to mirror in the pool's default namespace. With
`mode = "pool"`, Ceph mirrors all images with journaling. For snapshot
mirroring, list periods in days (`d`), hours (`h`) or minutes (`m`) in
the pool's `mirroring.snapshot_schedules`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph = {
  clients.rbd-peer = {
    entity = "client.rbd-mirror-peer";
    meshId = top.self.idr.meta.roles.storage-b.cephBId;
    psk = {sopsFile = ./site-b-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    key = cephxKey ./rbd-peer.enc.json;
    caps = {mon = "profile rbd-mirror-peer"; osd = "profile rbd";};
  };
  cluster.rbd.rbd = {
    mirroring.snapshot_schedules = ["1h"];
    images.disk.mirroring = "snapshot";
  };
};
```

On the receiver, name the sending site in the pool's `mirroring.peers`
and set `client` to the peer's cephx entity. Use `direction = "rx-only"`
to receive images, or keep the default `"rx-tx"` to send images too.

```nix
# nix/role/storage-b/nixos-module.nix, in the ceph-b service
idr.ceph = {
  peers.site-a = let
    storage = top.self.idr.meta.roles.storage;
    sender = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${storage.id}".idr.ceph;
    client = sender.clients.rbd-peer;
  in {
    meshId = storage.cephId;
    fsid = "6f1c2a34-9d0e-4b7a-8c15-2e9f0a1b3c4d";
    mons = ["a" "b" "c"];
    psk = client.psk;
    inherit (client) entity;
    key = client.key;
  };
  cluster = {
    auth."client.rbd-mirror.a".key = cephxKey ./rbd-mirror-a.enc.json;
    rbd.rbd.mirroring.peers.site-a = {
      client = "client.rbd-mirror-peer";
      direction = "rx-only";
    };
  };
};
```

For CephFS, declare the receiving filesystem and give the sender's
managers and mirror daemon a client with access to it.

```nix
# nix/role/storage-b/nixos-module.nix, in the ceph-b service
idr.ceph.clients.fs-peer = let
  storage = top.self.idr.meta.roles.storage;
  sender = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${storage.id}".idr.ceph;
in {
  entity = "client.mirror-remote";
  meshId = storage.cephId;
  psk = sender.peers.site-b.psk;
  key = cephxKey ./mirror-remote.enc.json;
  caps = {
    mon = "allow r";
    mds = "allow rwps fsname=backup";
    osd = "allow rw tag cephfs data=backup";
    mgr = "allow r";
  };
};
```

On the sender, name the receiving site under the filesystem's
`mirroring.peers`. Set `client` to the peer's entity and `fs` to the
receiving filesystem. The `mirroring` declaration enables the manager
module of the same name. Ceph copies snapshots of the paths in `directories`.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph = {
  peers.site-b = {
    meshId = top.self.idr.meta.roles.storage-b.cephBId;
    fsid = "7c2e1d3a-4b5f-4e6a-9d8c-1f2e3d4c5b6a";
    mons = ["x"];
    psk = {sopsFile = ./site-b-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    entity = "client.mirror-remote";
    key =
      top.self.nixosConfigurations.storage-b.config.system.services."ceph-b-${top.self.idr.meta.roles.storage-b.id}".idr.ceph.clients.fs-peer.key;
  };
  cluster = {
    auth."client.cephfs-mirror.a".key = cephxKey ./cephfs-mirror-a.enc.json;
    fs.shared.mirroring = {
      peers.site-b = {client = "client.mirror-remote"; fs = "backup";};
      directories = ["/projects"];
    };
  };
};
```

A pool or filesystem mirrors only with its declared peers. A filesystem
copies snapshots only for its declared directories. Omitting an image's
`mirroring` leaves mirroring enabled.

### Rotate keys

Replace the cephx secret for a manager, OSD, metadata server, client or
`keys.admin` and deploy the change. The cluster updates the entity's key.
A daemon picks it up on its rolling restart.

Replace the secret for `keys.mon` and deploy it to every monitor machine.
The monitors use the old key until every monitor machine has the new one,
then restart together. For those few seconds the cluster has no monitors.
Clients and OSDs continue serving data.

When a client's key changes, the service restarts with its new keyring.
The host automatically detaches the service's kernel RBD maps and CephFS
mounts, then attaches them again with the new key.

### Dashboard

Declare every dashboard user to keep under
`idr.ceph.cluster.mgr.dashboard.users`.
Declaring a user enables the `dashboard` manager module. Store the bcrypt
hash from `mkpasswd --method=bcrypt` in the user's `password_hash` secret.
List the user's `roles` (default `["administrator"]`). Set `name` and
`email` as needed. Set `enabled = false` to block sign-in.

Give `ssl.cert` the certificate chain and `ssl.certKey` its RSA private
key. When issuing a dashboard certificate by ACME, include
`"--key-type" "rsa4096"` in `generate.acme.legoFlags`.
The active manager serves HTTPS on port 8443 by default. To serve
HTTP on port 8080 without a certificate, set
`idr.ceph.cluster.config.mgr."mgr/dashboard/ssl" = false`.
See [certificates](../idr/certs/README.md).

The cluster service opens both dashboard ports to its own instances.
For each service that uses the dashboard, list its TCP port (8443 for
HTTPS or 8080 for HTTP) in the peer's `inbound` on the cluster service.

```nix
# nix/role/console/flake-module.nix
idr.meta.roles.console.consoleId = "a7a7a7a7a7a7";
```

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.mesh.peers.${top.self.idr.meta.roles.console.consoleId} = {
  psk = {sopsFile = ./console-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.https = {proto = "tcp"; port = 8443;};
};
idr.ceph.cluster.mgr.dashboard = {
  users.operator = {
    password_hash = {sopsFile = ./dashboard.enc.json; key = "operator";};
    roles = ["read-only"];
  };
  ssl = let
    tls = top.config.idr.secrets."dashboard-${meta.id}";
  in {
    cert = tls.certificate.cert;
    certKey = tls;
  };
};
```

### Monitoring

Enable `prometheus` in `idr.ceph.cluster.mgr.modules`. The active manager
serves metrics over HTTP on port 9283 by default. The cluster service
opens this port to its own instances. A
[telemetry collector](../telemetry/README.md) on each machine with a manager
reads them. The `idr-ceph` alerts cover missing manager metrics, health
warnings and errors, down OSDs and high raw capacity use. The checks
combine the managers' reports so a standby can return an empty scrape.

Declare `cluster.auth."client.crash".key` to collect crash reports. Each
storage machine posts its daemons' reports to the cluster. List them with
`idr-ceph <service> ceph crash ls`.

On the monitor machine applying the declaration, read
`/run/idr-ceph-<service>-apply/status.json`. In version 1, `state.time` is
the Unix time when the last pass ended. Check `state.ok` for success. On a
completed pass, `state.changed` counts the steps attempted. Other monitor
machines can have an older file or none yet. For the example service, read
the reason for a failure with `journalctl -u ceph-<role-id>-apply.service`.
