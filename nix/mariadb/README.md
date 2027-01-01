## MariaDB

For high availability, run [MariaDB Galera Cluster](https://mariadb.com/docs/galera-cluster)
on three machines in the [service mesh](../mesh/README.md). Each member
keeps a full copy of the databases. If one machine fails, the other two
can still serve the shop.

### Database role

Enable the same role on all three machines, with a separate
[persistent directory](../systemd/README.md#data-directories-of-modular-services)
on each. The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "aaaaaaaaaaaa";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";
```

```nix
# In the orders role, whose module takes pkgs as an argument
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets."orders-${meta.id}".type = "zfs_fs";
  environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-mariadb];

  system.services."orders-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.mariadb];
    idr.mesh.id = meta.ordersId;
    idr.dataDirs.default = {path = "/p1/orders-${meta.id}"; requiredMount = true;};
    idr.mariadb = {
      galera = {
        enable = true;
        psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      settings.mysqld.max_connections = 200;
      telemetry.port = 9104;
      databases.orders.characterSet = "utf8mb4";
      clients.shop = {
        meshId = top.self.idr.meta.roles.shop.shopId;
        psk = {sopsFile = ./shop.enc.json; key = "psk"; generate.wireguard.psk = true;};
        password = {sopsFile = ./shop.enc.json; key = "password"; generate.password = {};};
        rotation.names = ["shop" "shop-b" "shop-c"];
        databases.orders.privileges = ["SELECT" "INSERT" "UPDATE" "DELETE"];
      };
    };
  };
};
```

[Generate the secrets](../secrets/README.md#generate-a-sops-value) before
deployment. Each client machine can read its entire SOPS file. Keep the
members' PSK separate and use one file per application. The
[mesh rotates the PSKs](../../docs/mesh-operations.md#rotate-a-psk).

Start the members together. The mesh chooses one to initialize the
cluster. The others copy its data and join. Each member needs its own
disk. Wait for all three to [synchronize](#cluster-operations) before
relying on redundancy.

IDR creates each database named under `clients`. Set its `characterSet`
and `collation` under `databases` at creation, or declare it there without
granting any access. The shop can read and change rows in `orders`. Use a
separate login for [schema changes with Goose](../goose/README.md#use-mariadb).
Create InnoDB tables with primary keys
for [replication](https://mariadb.com/docs/galera-cluster/reference/mariadb-galera-cluster-known-limitations).

One member applies database, login and grant declarations after
deployment and checks them every five minutes. Set `adopt = true` on a
client to take over existing accounts under its login names and replace
their passwords. Removing a client locks its accounts and revokes its
managed grants. The databases, data and any grants made outside IDR
remain. Check `journalctl -u orders-<role-id>-provision` on the members for
errors.

### Applications

Import the client module from any machine running the role. Here the shop
reads a JSON file containing `user` and `password` on startup and on SIGHUP,
and runs `DB_INIT_SQL` on each new connection when set.

```nix
# In the shop role, whose module takes pkgs as an argument
system.services."shop-${meta.id}" = {config, lib, ...}: let
  orders = top.self.nixosConfigurations.db1.config.system.services."orders-${top.self.idr.meta.roles.orders.id}";
  db = config.idr.mariadb-client.shop;
in {
  imports = [orders.idr.mariadb.clients.shop.module];
  idr.mesh.id = meta.shopId;
  # ... the shop process
  idr.mariadb-client.shop.onChange = "reload";
  systemd.service = {
    environment = {
      DB_HOST = db.host;
      DB_PORT = toString db.port;
      DB_NAME = "orders";
      DB_INIT_SQL = lib.mkIf db.galera "SET SESSION wsrep_sync_wait = 1";
      DB_CREDENTIALS_FILE = db.credentials.path;
    };
    serviceConfig.ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
  };
};
```

Use distinct client names when importing several database connections
into one application. For a process that reads its login only on startup,
omit `onChange` and `ExecReload` and give it `db.user` and `db.passwordFile`.
A new login then restarts the application. `db.password` is the secret itself.

Connect over TCP. The mesh encrypts connections and resolves `db.host`
to ready members. Retry by name while grants take effect and when a
member leaves. Any ready member can accept writes. On a
[transaction conflict](https://mariadb.com/docs/galera-cluster/galera-architecture/certification-based-replication),
retry the whole transaction, including when error 1213 comes from
`COMMIT`. If the connection drops during commit, check the outcome
before retrying.

`db.galera` is true for a Galera cluster. To read a previous write
from a different member, set
[`wsrep_sync_wait`](https://mariadb.com/docs/galera-cluster/reference/galera-cluster-system-variables#wsrep_sync_wait)
to `1` on the reading session. Reads then wait for that member to catch up.

### Rotate a login

Reserve three login names for the shop. The first deployment provisions
`shop` and prepares `shop-b` with the next password. Verify that both
logins work on all members before the first promotion. Run
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
when due, commit the encrypted changes and deploy all members and clients
in either order. Complete the rollout within the overlap, 48 hours by
default. Allow existing connections to drain and confirm the new login
before another rotation. Adjust the overlap with `rotation.retainFor`
in seconds.

For a fixed login, omit `rotation`, set `password.rotate = null` and
optionally override the client's name with `user`. To rotate manually,
add a second client with the same grants, its own password and the same
peer settings. Verify its access, switch the application and wait for
all instances to reconnect before removing the first client.

### Server settings

Use MariaDB option groups under `settings`. Set the SQL port with
`idr.mariadb.port` (3306 by default). To require TLS in addition to mesh
encryption, issue the server certificate for `${meta.ordersId}.mesh` as in the
[private CA example](../idr/certs/README.md#certificate-authorities).
Give the shop the CA trust bundle and enable certificate verification in
its database driver.

```nix
# In the orders service
idr.mariadb.settings.mysqld = {
  ssl_cert = top.config.idr.secrets."server-chain-${meta.id}";
  ssl_key = top.config.idr.secrets."server-${meta.id}";
  require_secure_transport = true;
};
```

The server reloads renewed TLS files for new connections. Other option
changes restart it. Keep the previous encryption keys for tables that
still use them. Set `rotate = null` on a file encryption key and follow
the key management plugin's procedure for adding a new version.

### Cluster operations

Run `idr-mariadb <service> [arguments]` as root to administer a member
over its Unix socket. Check [Galera status](https://mariadb.com/docs/galera-cluster/high-availability/monitoring-mariadb-galera-cluster).

```console
# idr-mariadb orders-<role-id> -e "SHOW GLOBAL STATUS LIKE 'wsrep_%'"
```

Check for `wsrep_cluster_status = Primary`, `wsrep_ready = ON` and
`wsrep_local_state_comment = Synced`. The members should agree on
`wsrep_cluster_state_uuid` and `wsrep_cluster_size`.

To add a member, start another VM with the same role and a fresh disk.
The mesh generates a unique [instance name](../mesh/README.md#named-instances).
To choose a fixed name, give the role an option for it and set that on the
machine before first start:

```nix
# In the orders role, in options.idr.roles.${meta.name}
instanceName = lib.mkOption {
  type = lib.types.nullOr lib.types.str;
  default = null;
  description = "Name of this machine's instance, in place of a generated one.";
};

# In the orders service
idr.mesh.instanceName = lib.mkIf (cfg.instanceName != null) cfg.instanceName;
```

```nix
# nix/machine/db4/configuration.nix
idr.roles.${top.self.idr.meta.roles.orders.name}.instanceName = "orders-04";
```

During a full copy, the donor can block writes. Wait until the new member
is synced and the cluster size has increased before stopping another member.

To move an existing member, stop the original instance and move the
whole `/p1/orders-<role-id>` directory, including `instance-name.json` and
`data/`, to its replacement. To retire a member, stop it cleanly, disable
its role and verify the remaining members agree on the new cluster size
before releasing storage. Keep a majority available.

During [rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts),
IDR waits for another ready member before restarting one. Keep the
replication ports `galera.ports.group`, `ist` and `sst` the same across
the cluster. The default `rsync` state transfer uses the mesh link.

[Back up a synced member](https://mariadb.com/docs/galera-cluster/galera-management/general-operations/backing-up-a-mariadb-galera-cluster)
before upgrading. Select a compatible build with `idr.mariadb.package`.
For a major version change, follow the
[Galera upgrade procedure](https://mariadb.com/docs/galera-cluster/galera-management/upgrading-galera-cluster)
for the versions involved, including `mariadb-upgrade` on each member
when required.

### Restart the whole cluster

After a full stop, start all members. If Galera recovers a primary
component, let the members rejoin normally. Otherwise, for example after
an orderly stop of every member, an operator must authorize one bootstrap.

1. Read the latest `Galera position of` entry in
   `journalctl -u orders-<role-id>` on each member. Compare positions from
   this start only.
2. Stop `orders-<role-id>` everywhere. Verify that no other copy is running
   or can start. Following [Galera's recovery procedure](https://mariadb.com/docs/galera-cluster/high-availability/resetting-the-quorum-cluster-bootstrap),
   choose the member with the latest committed state. Compare sequence
   numbers only within the same history UUID.
3. On that member alone, as root, substitute its exact `UUID:sequence`
   from the journal. IDR consumes the file once.

   ```console
   # printf '%s\n' '<uuid>:<sequence>' | install -m 0644 /dev/stdin /p1/orders-<role-id>/data/.idr-galera-bootstrap
   # systemctl start orders-<role-id>
   ```

4. Once the chosen member is primary and synced, start the other members
   and verify the cluster size.

### Single server

For a single server on the mesh, omit `galera` and use the same application
module. For local use without the mesh, put the server and application in
a private [network namespace](../network/README.md#place-a-service).
Omit the mesh ID or keep it with `idr.mesh.enable = false`.

```nix
# In the shop role, on a machine with /persist, in place of the service above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."shop-${meta.id}" = {};
  system.services."orders-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.mariadb];
    idr.network.join = "shop-${meta.id}";
    idr.dataDirs.default = {path = "/persist/orders-${meta.id}"; requiredMount = "/persist";};
    idr.mariadb.clients.shop = {
      password = {sopsFile = ./shop.enc.json; key = "password"; generate.password = {};};
      rotation.names = ["shop" "shop-b" "shop-c"];
      databases.orders.privileges = ["SELECT" "INSERT" "UPDATE" "DELETE"];
    };
  };
  system.services."shop-${meta.id}" = {
    imports = [config.system.services."orders-${meta.id}".idr.mariadb.clients.shop.module];
    idr.network.join = "shop-${meta.id}";
    # ... the shop process
    systemd.service.environment = let
      db = config.system.services."shop-${meta.id}".idr.mariadb-client.shop;
    in {
      DB_HOST = db.host;
      DB_PORT = toString db.port;
      DB_NAME = "orders";
      DB_USER = db.user;
      DB_PASSWORD_FILE = db.passwordFile;
    };
  };
};
```

The client module supplies `127.0.0.1`. A database restart interrupts
service. MariaDB stores the local service account as an administrator.
Before enabling or disabling the mesh, changing the mesh ID or renaming
the service, read `systemctl show orders-<role-id> -p User --value` and pin
`idr.mariadb.user` to that name. Keep the entire data directory, including
the hidden IDR state files.

### Monitoring

With [monitoring](../../docs/monitoring.md), a local exporter listens
on `127.0.0.1` at `telemetry.port`. Give servers sharing a network
namespace distinct ports. Alerts cover availability, connection limits,
refused connections, slow queries and failed or stalled provisioning.
For Galera they also cover member loss, readiness, synchronization,
flow control and queued writes.
