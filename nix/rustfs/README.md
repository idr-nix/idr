## RustFS

Run [RustFS](https://docs.rustfs.com/), an S3-compatible object store, as a
[single member](#a-single-member) or a cluster that grows by pools.
Applications on the [mesh](../mesh/README.md) reach the S3 API at the
cluster's `<id>.mesh`, each with access keys of its own. The module declares
buckets, policies and users from the configuration, and passes every other
setting to RustFS as the environment variable that RustFS reads.

### A cluster

Define the cluster in a role of its own. Every machine that enables the role
runs one member, and each further member needs no setting of its own: create
the machines from one configuration, each with its own empty disk and its
own machine ID. The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/storage/flake-module.nix
idr.meta.roles.storage.storageId = "aaaaaaaaaaaa";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";
```

```nix
# nix/role/storage/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.storage;
  cfg = config.idr.roles.${meta.name};
  shop = top.self.idr.meta.roles.shop;
  secret = key: {sopsFile = ./storage.enc.json; inherit key; generate.random = {}; rotate = null;};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the object storage";

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets."storage-${meta.id}".type = "zfs_fs";
    environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-rustfs-cli];

    system.services."storage-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.rustfs];
      idr.mesh.id = meta.storageId;
      idr.mesh.peers.${meta.storageId}.psk = {sopsFile = ./storage.enc.json; key = "members-psk"; generate.wireguard.psk = true;};
      idr.dataDirs.default = {path = "/p1/storage-${meta.id}"; requiredMount = true;};
      idr.rustfs = {
        accessKey = "admin";
        secretKey = secret "root-secret-key";
        cluster = {
          members = 4;
          rpcSecret = secret "rpc-secret";
        };
        buckets.reports.versioning = true;
        clients.shop = {
          meshId = shop.shopId;
          psk = {sopsFile = ./shop.enc.json; key = "psk"; generate.wireguard.psk = true;};
          keys.shop-a = {sopsFile = ./shop.enc.json; key = "secret-key"; generate.random = {};};
          rotation = {
            names = ["shop-a" "shop-b" "shop-c"];
            retainFor = 172800;
          };
          policy = {
            Version = "2012-10-17";
            Statement = [{
              Effect = "Allow";
              Action = ["s3:GetObject" "s3:PutObject" "s3:DeleteObject" "s3:ListBucket"];
              Resource = ["arn:aws:s3:::reports" "arn:aws:s3:::reports/*"];
            }];
          };
        };
      };
    };
  };
}
```

```nix
# nix/machine/storage-1/configuration.nix, and so in every further machine
idr.roles.${top.self.idr.meta.roles.storage.name}.enable = true;
```

The mesh rotates its [generated PSKs](../secrets/README.md#generate-a-sops-value).
Use `rotate = null` for the root and RPC secrets.
Only the storage machines and the shop's machines need the shop's file.

The first four members that start form the first pool. Fewer wait: a pool
has `cluster.members` members, on machines of their own. A member's start
ends once its pool serves, so deploy the machines of a pool at the same
time, with a `deploy` for each.

RustFS spreads each object over the pool's drives with parity, so that the
cluster with four members of one drive each keeps serving reads with two of
them gone and writes with one gone. Not every shape does. Two members do not
write while one of them is down or restarts, nor read with five drives each
or more. Three members with a multiple of five drives each do not serve then
either, unless `settings.RUSTFS_STORAGE_CLASS_STANDARD = "EC:5";` is set.
Choose `cluster.members`, `drives` and `port` before the first start: the
cluster keeps them for good.

Each member keeps its mesh name beside its data, here in
`/p1/storage-<role-id>/instance-name.json`, and the mesh keeps every
member's place in the [shared value](../mesh/README.md#shared-values)
`rustfs-pools`. Move that file with the data when you move a member to
another machine. With `drives = 2;` or more, a member has several drives:
map `default`, `drive2` and so on in
[`idr.dataDirs`](../systemd/README.md#data-directories-of-modular-services),
each to a disk of its own. Outside ZFS, a drive's disk does not hold the
root filesystem too: RustFS does not fill such a drive again once it was
replaced.

### More capacity

A cluster grows by whole pools. Start four more machines with the same
configuration: once all four are there, they form the second pool, and the
running members take it up without a restart. Until then they wait, and the
cluster serves as before. New objects then go to both pools, and existing
objects stay where they are. With `cluster.rebalance = true;`, RustFS also
spreads the existing objects to each pool that joins from then on; for one
that joined before, run
`idr-rustfs-cli storage-<role-id> rc admin rebalance start rustfs`. A pool
stays for good: its members keep their places, so do not decommission one
with RustFS's own commands.

```console
# idr-rustfs-cli storage-<role-id> pools
pool 1, active
  p1n1  i-6e0c5b9e-0c1f-4b7b-9a3e-3d2a51c0e7aa  this machine
  p1n2  i-1d0e7c44-7a3b-4f6e-b2a9-5e8c6f0a9b13  absent
  ...
pool 2, joining
  p2n1  i-0f6f2a57-9d8e-4f0a-8a55-7c1be2f4c9d1
  ...
waiting  i-b0a7c5d3-1c57-4c58-9d0b-5a3f3f1c2e10
```

A pool is `joining`, then `committing` while the members take it up, and
`active` once all of them serve it. That needs every member of the cluster
and of the pool to run. An instance that is `waiting` has no place yet: its
pool lacks members. One that is `absent` is on a machine that is down or
gone, and one that is `not ready` does not serve.

While an instance waits, no deployment to its machine ends: start the
machines of a pool together.

### Applications

An application's service imports the module that the cluster has for its
client, from any machine that runs the cluster:

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
  storage = top.self.nixosConfigurations.storage-1.config.system.services."storage-${top.self.idr.meta.roles.storage.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop";

  config = lib.mkIf cfg.enable {
    system.services."shop-${meta.id}" = {config, ...}: let
      s3 = config.idr.rustfs-client.shop;
    in {
      imports = [storage.idr.rustfs.clients.shop.module];
      idr.mesh.id = meta.shopId;
      process.argv = [(lib.getExe pkgs.shop)];
      systemd.service = {
        environment = s3.environment;
        serviceConfig.LoadCredential = "s3-secret-key:${s3.secretKey.path}";
      };
    };
  };
}
```

The module makes the cluster the shop's mesh peer, provides the secret key
on the shop's machines and restarts the shop's main unit when it changes.
The shop reads the key from `$CREDENTIALS_DIRECTORY/s3-secret-key`.

| `idr.rustfs-client.<name>` | Value |
|---|---|
| `endpoint` | `http://<id>.mesh:9000`, the members that serve |
| `host`, `port`, `region` | The endpoint's parts, and the region to sign for |
| `accessKey` | The client's active access key |
| `secretKey` | Its secret key as a secret, with `path` and `group` |
| `environment` | `AWS_ENDPOINT_URL`, `AWS_REGION` and `AWS_ACCESS_KEY_ID`, or `AWS_SHARED_CREDENTIALS_FILE` in reload mode |
| `onChange` | `"restart"` by default, or `"reload"` for a client that rereads the credentials file |

Address buckets in the path, as `http://<id>.mesh:9000/reports/key`.
WireGuard encrypts the connections. Another module's S3 settings take the
same values, such as Loki's `storage_config.aws`.

### Rotate client credentials

For automatic rotation, give `rotation.names` three distinct access keys
dedicated to the same client. RustFS manages and can delete all three users.
Give only the first a rotating generated secret in `keys`. Each user gets
the client's policies. Use policies that work with all three names.

First deploy the storage members and verify that `shop-a` and `shop-b`
can both access the application's objects. Each subsequent
[rotation](../../docs/key-rotation.md#generated-secrets) promotes the prepared
pair and prepares the next one. Deploy members and clients in any order
within 24 hours. The controller retires the outgoing user after `retainFor`
seconds from promotion. Include deployment time, the lifetime of presigned
URLs and a margin. Verify each prepared key before its promotion.

For a shop that reloads the default AWS profile, set
`idr.rustfs-client.shop.onChange = "reload";` in the shop service above,
keep `systemd.service.environment = s3.environment;` and omit `LoadCredential`.
The service reloads with a single file containing both keys.

For manual rotation, omit `rotation` and pin generated keys with `rotate = null`.
Add the new key to `keys`, keep the old one as
`activeKey`, and deploy the cluster. Once
`idr-rustfs-cli storage-<role-id> rc admin user info rustfs <new key>` shows
the key, name it in `activeKey` and deploy the cluster and the application,
in any order. Then remove the old key. RustFS refuses a key that an
application used before the members had it for up to a minute more, which is
why the key comes first.

### Buckets, policies and users

```nix
# nix/role/storage/nixos-module.nix, in the storage service
idr.rustfs = {
  buckets.archive = {
    objectLock = true;
    quota = 500 * 1024 * 1024 * 1024;
    configuration.lifecycle.Rule = [{
      ID = "expire";
      Status = "Enabled";
      Filter.Prefix = "";
      Expiration.Days = 365;
    }];
  };
  policies.archive-read = {
    Version = "2012-10-17";
    Statement = [{
      Effect = "Allow";
      Action = ["s3:GetObject" "s3:ListBucket"];
      Resource = ["arn:aws:s3:::archive" "arn:aws:s3:::archive/*"];
    }];
  };
  users.auditor = {
    secretKey = secret "auditor-secret-key";
    policies = ["archive-read"];
  };
};
```

One member at a time applies the declarations, and only what changed:

- It creates each declared bucket and sets what the declaration names:
  `versioning`, `quota`, `policy` and each S3 `configuration`. What the
  declaration leaves out stays as it is.
- A bucket that is no longer declared stays, with its objects.
- Declaring a policy or user puts its name under the controller's
  management, even if it already exists. Removing the declaration deletes
  it. Policies and users that were never declared stay.
- A client's `policy` is the policy `client-<name>`, and each of its keys a
  user with that policy and the client's `policies`.

`configuration` takes S3's XML as attributes: an attribute set is an
element's children, and a list repeats the element.

### Settings

`idr.rustfs.settings` are
[RustFS's environment variables](https://docs.rustfs.com/) by name. A
[secret](../secrets/README.md#secrets-in-module-options) in place of a value
becomes its content, or its path under a name of a file: one that ends in
`_FILE` or `_JWT_PATH`, or that is of a client's key or of a certificate.

```nix
# nix/role/storage/nixos-module.nix, in the storage service
idr.rustfs.settings = {
  RUSTFS_REGION = "eu-central-1";
  RUSTFS_STORAGE_CLASS_STANDARD = "EC:2";
  RUSTFS_KMS_VAULT_TOKEN_FILE = secret "vault-token";
};
```

Choose the parity of `RUSTFS_STORAGE_CLASS_STANDARD` and
`RUSTFS_STORAGE_CLASS_RRS` before the first start too. Members that restart
one at a time with a new `RUSTFS_IAM_MASTER_KEY` do not read what the others
wrote. To replace it, first give the members the new value as
`RUSTFS_IAM_MASTER_KEY_OLD_KEYS`. Once all of them have restarted, make it
the `RUSTFS_IAM_MASTER_KEY` and the earlier one the
`RUSTFS_IAM_MASTER_KEY_OLD_KEYS`.

RustFS keeps the events and audit records that a target has not taken yet in
the data directory `targets`: map it in `idr.dataDirs` to keep them over a
reboot.

### Public access

Name the [ingress gateways](../envoy/README.md#gateways) that lead to the
cluster from outside, with the domains of the S3 API and of the web console:

```nix
# nix/role/storage/nixos-module.nix, in the storage service
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
  ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
};
idr.rustfs = {
  console.enable = true;
  gateways.public = {
    s3 = ["s3.example.com"];
    console = ["storage.example.com"];
  };
  settings.RUSTFS_BROWSER_REDIRECT_URL = "https://storage.example.com";
};
```

The ingress imports `idr.envoy.gateways.public.module` from the cluster's
configuration. Clients address buckets in the path, as
`https://s3.example.com/reports/key`. The S3 domains do not serve the
administration API; the console's domains do, for the console.

### Operation

`idr-rustfs-cli <service> rc <arguments>` runs RustFS's client `rc` as the
root user on a machine that runs a member. The alias `rustfs` is that
member:

```console
# idr-rustfs-cli storage-<role-id> rc admin info cluster rustfs
# idr-rustfs-cli storage-<role-id> rc bucket list rustfs
```

| Change | Effect |
|---|---|
| `settings`, `package`, a secret in `settings` | The members restart one at a time. |
| `secretKey` | The same, and console sessions and temporary credentials end. |
| Buckets, policies, users, clients and their keys | One member applies them; none restarts. |
| New machines with the same role | Wait for a whole pool, then join as one. |
| `cluster.rpcSecret` | See below. |

Keep `idr.mesh.rolling.maxConcurrency = 1` so two members cannot each rely
on the other's drives when they stop. Members waiting for a pool already
count as registered, so RustFS sets `maxUnavailable = "100%"` and checks
the active pools itself. A member
[restarts](../mesh/README.md#health-checks-and-rolling-restarts) only while
every other active member serves and reaches all the cluster's drives.
Allow for every member's turn in
`idr.mesh.rolling.admissionTimeoutSeconds`, 480 by default, and in the
machines' `activationTimeout`. A new RustFS version rolls through the
members like any restart.

When a member is gone for good with its disk, run
`idr-rustfs-cli storage-<role-id> pools` on another registered member. Wait
until the place shows as `absent` and retire it there. The next new machine
with the role takes it, and RustFS fills its drives again.

```console
# idr-rustfs-cli storage-<role-id> retire p1n3
```

Until `idr-rustfs-cli storage-<role-id> rc admin info disk rustfs --healing`
lists no drive, the objects of the new member are not all there yet: retire
no other place of the pool meanwhile, and deploy no change that restarts the
members.

A member whose machine is only down keeps its place. To retire a member
on a running machine, disable or remove the workload there first. Stopping
the service alone keeps its mesh registration. A retired member waits for
a place at startup and stops if it was still running. A
member whose `default` disk was replaced is a new member: empty its other
drives and retire the place it had. Another drive that was replaced fills
again by itself.

The members accept one `cluster.rpcSecret` at a time, so changing it
interrupts the cluster: stop the service on every member with
`systemctl stop storage-<role-id>`, then deploy all of them at the same time.

### Monitoring

On a machine with a [telemetry collector](../telemetry/README.md), RustFS
sends its metrics with OTLP; `idr.rustfs.otlp.traces = true;` adds its
traces. RustFS logs to the journal. Each member's control unit also reports
the member's view of the cluster, the pools and its own work as the metrics
`idr_rustfs_*`, with the cluster's mesh ID as `rustfs_cluster`. The
[dashboard](../telemetry/README.md#dashboards) **RustFS** shows them, and
the default alerts use them: a lost write quorum, drives that a member does
not reach, pools that all fill, instances that wait, a pool that is not
taken up, a retired place that stays empty and declarations that are not
applied.

### A single member

Without `cluster`, the service is one member with its own drives. It needs
no `rpcSecret`, and it never becomes a cluster: to grow later, start as a
cluster. Without `idr.dataDirs.default.path` it keeps its data locally and
loses it on an impermanent root after reboot.

To run outside the mesh, put the service and its local clients in one
private namespace. Omit `idr.mesh.id` on the service and both `meshId`
and `psk` on each client.

```nix
# nix/role/storage/nixos-module.nix, in place of the cluster above
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.storage;
  cfg = config.idr.roles.${meta.name};
  secret = key: {sopsFile = ./storage.enc.json; inherit key;};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.network.namespaces."storage-${meta.id}" = {};
    system.services."storage-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.rustfs];
      idr.network.join = "storage-${meta.id}";
      idr.dataDirs.default.path = "/persist/storage-${meta.id}";
      idr.rustfs = {
        accessKey = "admin";
        secretKey = secret "root-secret-key";
        buckets.reports = {};
        clients.shop = {
          keys.shop-2026 = secret "shop-secret-key";
          policies = ["readonly"];
        };
      };
    };
    system.services."shop-${meta.id}" = {
      imports = [config.system.services."storage-${meta.id}".idr.rustfs.clients.shop.module];
      idr.network.join = "storage-${meta.id}";
      # Application process and credentials as above.
    };
  };
}
```

The client gets `http://localhost:9000`. Keep
`/persist/storage-<role-id>/rustfs-applied.json` with the data. RustFS's
controller uses this record to remove users and policies that leave the
configuration.
