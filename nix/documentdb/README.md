## DocumentDB

Add DocumentDB to a dedicated [PostgreSQL](../postgresql/README.md)
cluster. Use one cluster per trust boundary. A login can reach every
logical database in the cluster. Its default database only selects the
initial namespace.

### PostgreSQL

Run the database role on three machines with separate datasets. Set up
a dedicated mesh etcd service and backups as in the PostgreSQL guide.
Use its mesh ID as `storeId` and share the client PSK between the two services.

```nix
# In the database role
system.services.history = {
  imports = [
    top.inputs.idr.modules.service.postgresql
    top.inputs.idr.modules.service.documentdb
  ];
  idr.mesh = {
    inherit id;
    peers.${storeId}.psk = {sopsFile = ./store-client.enc.json; key = "psk"; generate.wireguard.psk = true;};
    peers.${id}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
    tls.caSecret = {sopsFile = ./members.enc.json; key = "ca"; generate.random = {};};
  };
  idr.dataDirs.default = {path = "/p1/history"; requiredMount = true;};
  idr.postgresql = {
    etcd.meshId = storeId;
    databases.postgres.sql = ''
      SELECT documentdb_api.create_collection('messages', 'events');
    '';
  };
  idr.documentdb = {
    backend = "postgresql";
    clients.messages = {
      meshId = top.self.nixosConfigurations.messages-1.config.system.services.messages.idr.mesh.id;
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
# In the application role
system.services.messages = {config, ...}: let
  server = top.self.nixosConfigurations.db1.config.system.services.history;
  client = config.idr.documentdb-client.messages;
in {
  imports = [
    server.idr.documentdb.clients.messages.module
  ];
  idr.mesh.id = id;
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
system.services.history.idr.documentdb = {
  backend = "yugabytedb";
  allowPreview = true;
  clients.reports = {
    meshId = top.self.nixosConfigurations.reports-1.config.system.services.reports.idr.mesh.id;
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
# In the role
{
  idr.network.namespaces = {
    history = {};
    messages.links.history.proxies.documents = {
      listen = "127.0.0.1:10260";
      target = "127.0.0.1:10260";
    };
  };
  system.services.messages.idr.network.join = "messages";
  system.services.history = {
    imports = [
      top.inputs.idr.modules.service.postgresql
      top.inputs.idr.modules.service.documentdb
    ];
    idr.network.join = "history";
    idr.dataDirs.default = {path = "/p1/history"; requiredMount = true;};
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
system.services.history.idr.documentdb.users.alice = {
  password = {sopsFile = ./alice.enc.json; key = "password"; generate.password = {}; rotate = null;};
  access = "readAnyDatabase";
};
```

Use the backend's backup and recovery procedure. Preserve the SQL roles,
DocumentDB catalogs and collection tables together. Restore with the
same extension version and verify access through the gateway before
resuming application writes.
