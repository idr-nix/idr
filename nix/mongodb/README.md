## MongoDB

Run the same role on three machines. Each needs an independent durable
dataset. MongoDB Community Edition uses the SSPL. The default package
allows that package specifically.

```nix
# In the database role
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets.history.type = "zfs_fs";
  environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-mongodb];
  system.services.history = {
    imports = [top.inputs.idr.modules.service.mongodb];
    idr.mesh.id = id;
    idr.mesh.peers.${id}.psk = {sopsFile = ./members.enc.json; key = "psk";};
    idr.dataDirs.default = {path = "/p1/history"; requiredMount = true;};
    idr.mongodb = {
      settings.replication.replSetName = "history";
      initialMembers = 3;
      memberKeys = [{sopsFile = ./members.enc.json; key = "key";}];
      adminPassword = {sopsFile = ./members.enc.json; key = "admin";};
      clients.messages = {
        meshId = (lib.importJSON ../messages/meta.json).id;
        psk = {sopsFile = ./messages.enc.json; key = "psk";};
        password = {sopsFile = ./messages.enc.json; key = "password";};
        database = "history";
        roles = [{role = "readWrite"; db = "history";}];
      };
    };
  };
};
```

Use `wg genpsk` for each PSK and `openssl rand -base64 48` for each key
and password. Keep application secrets apart from member secrets.

### Applications

```nix
# In the application role
system.services.messages = {config, ...}: let
  database = top.self.nixosConfigurations.db1.config.system.services.history;
  client = config.idr.mongodb-client.messages;
in {
  imports = [
    database.idr.mongodb.clients.messages.module
  ];
  idr.mesh.id = id;
  idr.mongodb-client.messages.options.maxPoolSize = 30;
  systemd.service.environment = {
    MONGODB_URI = client.url;
    MONGODB_USER = client.user;
    MONGODB_PASSWORD_FILE = client.password.path;
  };
  # The application's process and unit settings
};
```

Mesh SRV records supply the named seeds. MongoDB drivers discover the
primary and pool connections per server. Reuse one client per process.
WireGuard protects the connection. For example, with Mongoose:

```js
import mongoose from "mongoose";
import { readFileSync } from "node:fs";

await mongoose.connect(process.env.MONGODB_URI, {
  user: process.env.MONGODB_USER,
  pass: readFileSync(process.env.MONGODB_PASSWORD_FILE, "utf8").replace(/\n+$/, ""),
});
```

To rotate a login, add a second secret under `otherPasswords.messages2`
on the client declaration. Deploy, then select `activeUser = "messages2"`
and deploy. Keep the old login until every application has switched.
When replacing `adminPassword`, retain the old value under
`previousAdminPassword` until the new login works.
For member keys, deploy both with the current key first, then reverse
their order and deploy again before removing the old key.

### Operations

A member's unit is active once MongoDB answers locally, also before the
first election or during an initial copy. A router's unit is active while
it waits for the config servers. Both receive traffic only once [the mesh
reports them ready](../mesh/README.md#health-checks-and-rolling-restarts).
Check `idr-mesh status` after a deployment. A member has 15 minutes to
recover its storage by default. For more, raise
`systemd.service.serviceConfig.TimeoutStartSec`.

Keep the dataset and its `instance-name.json` together when moving a
member. Another machine with empty storage joins as a new member.
To retire one, disable its role, then run `rs.remove(host)` on the
primary. Check `rs.status()` before destroying storage. Keep a majority
available during replacement. A stopped machine retains its vote.
For coordinated restarts, the member checks that the remaining voters
can elect a primary and acknowledge majority writes. A primary first
hands over to an electable secondary. An explicit stop still goes ahead.

Use `settings` for the upstream server configuration. Set replica-set
initiation options in `replicaConfig` and give a named member its
admission options in `memberSettings.<name>`, for example `priority = 2;`.
Use `rs.reconfig()` for changes to existing members. For sharding, use
separate mesh services for each replica set and for the routers. Set
`settings.sharding.clusterRole` to `configsvr` or `shardsvr` on the
respective sets and `settings.sharding.configDB` to the config server
replica set connection string on the routers. Give these services the
same member keys and mesh connectivity to one another. Declare clients
on the routers.

```nix
# In the router service, with the component peers declared
idr.mongodb.sharding = {
  shards.eu = {
    connection = "eu/first.123456abcdef.mesh:27017,second.123456abcdef.mesh:27017,third.123456abcdef.mesh:27017";
    zones = ["EU"];
  };
  databases.history = {
    primaryShard = "eu";
    collections.messages.shardKey = [{conversationId = "hashed";}];
  };
};
```

Order compound keys as a list of single-field attributes. Declare
collection `zones` as a list of `{zone; min; max;}` with Extended JSON
bounds. Review placement differences in the apply unit's journal.
Move existing data, reshard and drain shards with MongoDB's tools.
Removing a shard declaration leaves the shard registered.

### Monitoring and backups

Set the same passwords on every member. Schedule backups on one replica
set per cluster. For a sharded cluster, run agents on all shard and config
server members. Reserve the backup identity for PBM, which has unrestricted
privileges. Connect external storage through an [egress gateway](../envoy/README.md#gateways).

```nix
system.services.history.idr.mongodb = {
  exporter.password = {sopsFile = ./members.enc.json; key = "metrics";};
  backup = {
    password = {sopsFile = ./members.enc.json; key = "backup";};
    schedule = "daily";
    settings = {
      storage = {
        type = "s3";
        s3 = {
          region = "eu-central-1";
          bucket = "example-backups";
          prefix = "history";
          credentials = {
            access-key-id = "EXAMPLE";
            secret-access-key = {sopsFile = ./storage.enc.json; key = "secret";};
          };
        };
      };
      pitr.enabled = true;
    };
  };
};
```

Check the local collector for `mongodb_up` and the journal of
`history-backup` for failed snapshots. The elected member applies the PBM
configuration before taking a logical backup. Verify the backup and
oplog ranges before relying on them. The administration wrapper enters
the member's network and supplies PBM's credentials.

```console
# idr-mongodb history pbm status
# idr-mongodb history pbm list
```

Stop applications before restoring. Select a snapshot from the list
or a timestamp within a continuous PITR range. For example, restore
the messages collection to the named snapshot with

```console
# idr-mongodb history pbm restore 2026-12-14T20:45:51Z --ns=history.messages --wait
```

For a cluster restore to a point in time, use `pbm restore --time
2026-12-14T20:50:00 --wait` through the same wrapper. Verify the documents
before resuming writes. Set PBM's `lifecycle` policy in `backup.settings`
for retention.

### Version changes

Check the [upstream upgrade instructions](https://www.mongodb.com/docs/manual/release-notes/)
for the target series and take a backup first. For a major upgrade of a
sharded cluster, deploy the config-server replica set, the shard replica
sets and the routers in that order. Wait for all members of a replica set
to return to health before changing another. Use `idr-mongodb history`
to open the shell. Set the feature compatibility version explicitly
after validating the new binaries and their clients.

### Team access

Use an Envoy ingress with a TLS listener named `mongodb` and a
[step-ca](../step-ca/README.md) group certificate. Each person also
authenticates with a database login.

```nix
system.services.history = {
  idr.mongodb = {
    users.alice = {
      password = {sopsFile = ./alice.enc.json; key = "password";};
      roles = [{role = "read"; db = "history";}];
    };
    gateways.public = {
      ca = ./ca-root.crt;
      groups = ["analysts"];
    };
  };
  idr.envoy.gateways.public = {
    id = "b2b2b2b2b2b2";
    psk = {sopsFile = ./ingress.enc.json; key = "psk";};
    ingress.certificates = [top.config.idr.certs.history];
  };
};
```

Import `history.idr.mongodb.gateways.public.module` in the ingress
service. Use `directConnection=true` for a replica set through this
listener. The ingress selects the writable primary for new connections.
Use the router service's gateway for a sharded deployment.
