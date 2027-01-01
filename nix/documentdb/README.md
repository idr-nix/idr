## DocumentDB

Add DocumentDB to a dedicated [PostgreSQL](../postgresql/README.md)
cluster. Use one cluster per trust boundary. A login can reach every
logical database in the cluster. Its default database only selects the
initial namespace.

### PostgreSQL

Run the `history` role on three machines with separate datasets. Set up
a dedicated mesh etcd service, here `history-store`, and backups as in the
PostgreSQL guide. Share the client PSK between the two services. The roles
declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/history/flake-module.nix
idr.meta.roles.history.historyId = "aaaaaaaaaaaa";
idr.meta.roles.history.historyStoreId = "bbbbbbbbbbbb";

# nix/role/messages/flake-module.nix
idr.meta.roles.messages.messagesId = "cccccccccccc";
```

```nix
# In the history role
disko.devices.zpool.p1.datasets."history-${meta.id}".type = "zfs_fs";
system.services."history-${meta.id}" = {
  imports = [
    top.inputs.idr.modules.service.postgresql
    top.inputs.idr.modules.service.documentdb
  ];
  idr.mesh = {
    id = meta.historyId;
    peers.${meta.historyStoreId}.psk = {sopsFile = ./store-client.enc.json; key = "psk"; generate.wireguard.psk = true;};
    peers.${meta.historyId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
    tls.caSecret = {sopsFile = ./members.enc.json; key = "ca"; generate.random = {};};
  };
  idr.dataDirs.default = {path = "/p1/history-${meta.id}"; requiredMount = true;};
  idr.postgresql = {
    etcd.meshId = meta.historyStoreId;
    databases.postgres.sql = ''
      SELECT documentdb_api.create_collection('messages', 'events');
    '';
  };
  idr.documentdb = {
    backend = "postgresql";
    clients.messages = {
      meshId = top.self.idr.meta.roles.messages.messagesId;
      psk = {sopsFile = ./messages.enc.json; key = "psk"; generate.wireguard.psk = true;};
      password = {sopsFile = ./messages.enc.json; key = "password"; generate.password = {}; rotate = null;};
      access = "readWriteAnyDatabase";
    };
  };
};
```

DocumentDB adds its extensions to the selected PostgreSQL package,
version 18 by default. Version 17 is also packaged. For an existing cluster, restart members by turns
to apply the preload settings.

Choose `readAnyDatabase` for readers. With `readWriteAnyDatabase`, create
collections and indexes separately through the SQL backend. Disable
automatic creation in the application. Reserve `clusterAdmin` for clients
that need administrative access. Use distinct SQL login names across
the cluster.

For `findOneAndUpdate` with `upsert` and `$setOnInsert`, DocumentDB 1.2
can report `updatedExisting: false` on a repeated write and return the
same `lastErrorObject.upserted` to two concurrent writers. To identify
the insert, generate a fresh UUID per attempt, include it in
`$setOnInsert` and read the document by ID to compare the stored UUID.
Applications that rely on MongoDB's result metadata need native MongoDB.

### Applications

```nix
# In the messages role
system.services."messages-${meta.id}" = {config, ...}: let
  server = top.self.nixosConfigurations.db1.config.system.services."history-${top.self.idr.meta.roles.history.id}";
  client = config.idr.documentdb-client.messages;
in {
  imports = [
    server.idr.documentdb.clients.messages.module
  ];
  idr.mesh.id = meta.messagesId;
  systemd.service.environment = {
    MONGODB_URI = client.url;
    MONGODB_USER = client.user;
    MONGODB_PASSWORD_FILE = client.password.path;
  };
  # The application's process and unit settings
};
```

Supply the user and password separately to the driver, as in the
[MongoDB example](../mongodb/README.md#applications). For PostgreSQL,
Envoy in the application workload connects to the primary's gateway over
TLS. Give each connection its own local `port` when importing several
clusters. Reuse the driver's pool. The gateway manages the SQL connections.

For uninterrupted password rotation, declare a second login with the same
access and mesh credentials. A login's `database` defaults to its own name,
so set it to the first login's, here `database = "messages";`. Deploy the
login before switching applications to its module. Remove the original login
after every application has switched.

The module turns off pg_cron's run history, which DocumentDB's jobs would
fill without end, so `cron.job_run_details` stays empty. A failed job is in
the service's journal. To record runs, set
`idr.postgresql.patroni.settings.postgresql.parameters."cron.log_run" = true`.

An update of the DocumentDB package also updates its extensions in the
database, once a member with the new version leads. Back up first and
deploy all members together: the older package does not work on the updated
database, so do not roll such a deployment back. While the update fails,
the declared grants and `sql` wait, and `idr_postgresql_apply_failing` is 1.

### YugabyteDB preview

On a three-master [YugabyteDB](../yugabytedb/README.md) service, keep
its placement and backup settings. Add the DocumentDB module and the
mesh CA as above. Use the following backend settings in the service.

```nix
# nix/role/reports/flake-module.nix
idr.meta.roles.reports.reportsId = "dddddddddddd";

# In the history service on YugabyteDB, in place of idr.documentdb above
idr.documentdb = {
  backend = "yugabytedb";
  allowPreview = true;
  clients.reports = {
    meshId = top.self.idr.meta.roles.reports.reportsId;
    psk = {sopsFile = ./reports.enc.json; key = "psk"; generate.wireguard.psk = true;};
    password = {sopsFile = ./reports.enc.json; key = "password"; generate.password = {}; rotate = null;};
    access = "readAnyDatabase";
  };
};
```

Drivers discover gateways through mesh SRV records. This preview lacks
secondary indexes and requires `clusterAdmin` for writes. Initialize a
collection before concurrent upserts. Two requests that both try to
create it can leave one reporting a collection creation error. Keep production
workloads on a validated backend.

### One instance outside the mesh

Keep the database in a private namespace of its own. In particular,
YugabyteDB trusts the extension's local SQL connections. Give applications
only the MongoDB port through a [socket proxy](../network/README.md#proxy-individual-sockets).

```nix
# In the messages role, in place of the service above
{
  disko.devices.zpool.p1.datasets."history-${meta.id}".type = "zfs_fs";
  idr.network.namespaces = {
    "history-${meta.id}" = {};
    "messages-${meta.id}".links."history-${meta.id}".proxies.documents = {
      listen = "127.0.0.1:10260";
      target = "127.0.0.1:10260";
    };
  };
  system.services."messages-${meta.id}" = {
    idr.network.join = "messages-${meta.id}";
    # ... the application's process and unit settings
  };
  system.services."history-${meta.id}" = {
    imports = [
      top.inputs.idr.modules.service.postgresql
      top.inputs.idr.modules.service.documentdb
    ];
    idr.network.join = "history-${meta.id}";
    idr.dataDirs.default = {path = "/p1/history-${meta.id}"; requiredMount = true;};
    idr.documentdb = {
      backend = "postgresql";
      users.messages = {
        password = {sopsFile = ./messages.enc.json; key = "password";};
        access = "readAnyDatabase";
      };
      gateway.settings.CertificateOptions = {
        CertType = "PemFile";
        FilePath = {sopsFile = ./gateway.enc.json; key = "cert";};
        KeyFilePath = {sopsFile = ./gateway.enc.json; key = "key";};
      };
    };
  };
}
```

Connect to `mongodb://127.0.0.1:10260/messages?tls=true&authSource=admin&authMechanism=SCRAM-SHA-256&retryWrites=false`
with the login and password. Use a certificate valid for `127.0.0.1` and
trust its issuer in the application. The gateway watches the certificate
and key. Without `CertificateOptions` it generates a self-signed certificate
for `localhost` in its runtime directory on startup.

### Team access and recovery

Use the [MongoDB ingress example](../mongodb/README.md#team-access)
with `idr.documentdb.gateways` and import its `module` on the ingress.
For a personal login, give the same password and access options as for
a client, without a mesh peer.

```nix
# In the history service
idr.documentdb.users.alice = {
  password = {sopsFile = ./alice.enc.json; key = "password"; generate.password = {}; rotate = null;};
  access = "readAnyDatabase";
};
```

Use the backend's backup and recovery procedure. Preserve the SQL roles,
DocumentDB catalogs and collection tables together. Restore with the
same extension version and verify access through the gateway before
resuming application writes.
