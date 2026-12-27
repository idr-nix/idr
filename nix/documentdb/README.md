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
access and mesh credentials. Deploy it before switching applications to
its module. Remove the original login after every application has switched.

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
