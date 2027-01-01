## MongoDB

Run the same role on three machines. Each needs an independent durable
dataset. MongoDB Community Edition uses the SSPL. The default package
allows that package specifically. The roles declare their services' mesh IDs
in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/history/flake-module.nix
idr.meta.roles.history.historyId = "aaaaaaaaaaaa";

# nix/role/messages/flake-module.nix
idr.meta.roles.messages.messagesId = "bbbbbbbbbbbb";
```

```nix
# In the history role, whose module takes pkgs as an argument
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets."history-${meta.id}".type = "zfs_fs";
  environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-mongodb];
  system.services."history-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.mongodb];
    idr.mesh.id = meta.historyId;
    idr.mesh.peers.${meta.historyId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
    idr.dataDirs.default = {path = "/p1/history-${meta.id}"; requiredMount = true;};
    idr.mongodb = {
      settings.replication.replSetName = "history";
      initialMembers = 3;
      memberKeys = [{sopsFile = ./members.enc.json; key = "key"; generate.random = {bytes = 48; encoding = "base64";};}];
      adminPassword = {sopsFile = ./members.enc.json; key = "admin"; generate.password = {}; rotate = null;};
      clients.messages = {
        meshId = top.self.idr.meta.roles.messages.messagesId;
        psk = {sopsFile = ./messages.enc.json; key = "psk"; generate.wireguard.psk = true;};
        password = {sopsFile = ./messages.enc.json; key = "password"; generate.password = {};};
        rotation = {
          names = ["messages" "messages-b" "messages-c"];
          retainFor = 172800;
        };
        database = "history";
        roles = [{role = "readWrite"; db = "history";}];
      };
    };
  };
};
```

IDR [generates](../secrets/README.md#generate-a-sops-value) the PSKs,
member key and passwords. The mesh rotates its PSKs. Keep `rotate = null`
for credentials that need a coordinated change and separate application
secrets from member secrets.

### Applications

```nix
# In the messages role
system.services."messages-${meta.id}" = {config, ...}: let
  database = top.self.nixosConfigurations.db1.config.system.services."history-${top.self.idr.meta.roles.history.id}";
  client = config.idr.mongodb-client.messages;
in {
  imports = [
    database.idr.mongodb.clients.messages.module
  ];
  idr.mesh.id = meta.messagesId;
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

The client module restarts the application when its password changes.
For an application that reloads both fields together, give it the JSON
file containing `user` and `password` and configure its reload command.

```nix
# In the messages service
idr.mongodb-client.messages.onChange = "reload";
systemd.service.environment.MONGODB_CREDENTIALS_FILE = client.credentials.path;
```

### Rotate a login

`clients.messages.rotation` reserves three logins with identical roles.
Put the existing login first when enabling rotation. IDR starts there
even if the password has previously rotated.
Deploy once and confirm the prepared login works before promoting it. Read both
`client.user` and `client.password` or the JSON file on every change.

Run [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
in the database project. Deploy all servers and clients in either order
within 24 hours. The prepared login becomes current. MongoDB keeps the
outgoing login for `retainFor` seconds from promotion (two days by default)
and removes it on the next reconciliation after expiry. Allow for the
rollout and any client drain. Confirm the next login before rotating again.

For manual rotation, omit `rotation` and add a second secret under
`otherPasswords.messages2`. Deploy, then select `activeUser = "messages2"`
and deploy. Keep the old login until every application has switched.

### Rotate administrative and member credentials

When replacing `adminPassword`, retain the old value under
`previousAdminPassword` until the new login works.

For one rotating `generate.random` or `generate.password` member key, IDR
gives each server and router the current and [next key](../secrets/README.md#prepare-the-next-value).
Deploy that pair everywhere before the first rotation. Run
`idr-rotate-keys --generated` and deploy the whole cluster in any order.
During the rollout both pairs share the promoted key. Finish the rollout
before another rotation. For manual keys, deploy both with the current
key first, then reverse their order and deploy again before removing
the old key.

### Standalone

Without a mesh ID, run one server and its trusted applications in a
private [network namespace](../network/README.md). Omit the replica set
and member keys. The client module supplies a loopback URL and the same
login options as above.

```nix
# In the messages role, on one machine, in place of the service above
idr.network.namespaces."archive-${meta.id}" = {};
disko.devices.zpool.p1.datasets."history-${meta.id}".type = "zfs_fs";
system.services."history-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.mongodb];
  idr.network.join = "archive-${meta.id}";
  idr.dataDirs.default = {path = "/p1/history-${meta.id}"; requiredMount = true;};
  idr.mongodb = {
    adminPassword = {sopsFile = ./members.enc.json; key = "admin";};
    clients.messages = {
      password = {sopsFile = ./messages.enc.json; key = "password";};
      database = "history";
      roles = [{role = "readWrite"; db = "history";}];
    };
  };
};
system.services."messages-${meta.id}" = {
  imports = [config.system.services."history-${meta.id}".idr.mongodb.clients.messages.module];
  idr.network.join = "archive-${meta.id}";
  # Application settings as above
};
```

To retain a configured ID outside the mesh, set `idr.mesh.enable = false;`.
Replica sets, routers, PBM and team ingress use the mesh.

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
A set that cannot keep both without the member, such as two data members
and an arbiter, restarts it once every other voter is up. Majority writes
then wait for its return, and other writes reach one data member only. A
set of two voters loses its primary after the election timeout, 10 seconds
by default, and a restart of the only electable member leaves no primary
at once: neither set takes any write until the member returns.

Use `settings` for the upstream server configuration. Set replica-set
initiation options in `replicaConfig` and give a named member its
admission options in `memberSettings.<name>`, for example `priority = 2;`.
Give an arbiter or a member with priority 0 a fixed `idr.mesh.instanceName`
and keep `memberSettings` the same on every member. Before adding an arbiter
to an existing set, set its default write concern with `setDefaultRWConcern`:
where MongoDB refuses the arbiter without it, the primary admits no member
and adds or updates no login until then.
For TLS, use `net.tls.mode = "preferTLS"`: the member's own checks, exporter
and backup agent connect without it, and `requireTLS` would refuse them.
Use `rs.reconfig()` for changes to existing members. For sharding, use
separate mesh services for each replica set and for the routers. Set
`settings.sharding.clusterRole` to `configsvr` or `shardsvr` on the
respective sets and `settings.sharding.configDB` to the config server
replica set connection string on the routers. Give these services the
same member keys and mesh connectivity to one another. Give the routers
the config servers' `adminPassword` and `previousAdminPassword`. Declare
clients on the routers.

```nix
# nix/role/history/flake-module.nix, for the service of the shard eu
idr.meta.roles.history.euId = "123456abcdef";

# In the router service of the same role, with the component peers declared
idr.mongodb.sharding = {
  shards.eu = {
    connection = "eu/first.${meta.euId}.mesh:27017,second.${meta.euId}.mesh:27017,third.${meta.euId}.mesh:27017";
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

Set the same passwords on every member, also on an arbiter, and add `pbm`
to `exporter.collectors` on all of them or on none: members that differ
stop applying logins and admitting members. Schedule backups on one replica
set per cluster. For a sharded cluster, run agents on all shard and config
server members. Reserve the backup identity for PBM, which has unrestricted
privileges. Connect external storage through an [egress gateway](../envoy/README.md#gateways).

```nix
# In the history service
idr.mongodb = {
  exporter.password = {sopsFile = ./members.enc.json; key = "metrics"; generate.password = {}; rotate = null;};
  backup = {
    password = {sopsFile = ./members.enc.json; key = "backup"; generate.password = {}; rotate = null;};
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

Route the exporter's metrics to [Mimir](../mimir/README.md#rules-and-alerts).
In the `idr-mongodb` group, `IdrMongodbUnreachable` fires when the
exporter reports `mongodb_up = 0` for five minutes. Data members report
the health of arbiters, which run no exporter.

On a replica set the default `replicasetstatus` collector reports each
member's state, health and replication progress in `mongodb_members_state`,
`mongodb_members_health` and `mongodb_members_optimeDate`. The
[default alerts](../telemetry/README.md#alerts) in
`idr-mongodb-replica-set` name the reporting machine and service.

- `IdrMongodbPrimaryMissing` fires when a member sees no healthy primary
  for five minutes. During a partition, members can disagree.
- `IdrMongodbMemberUnhealthy` names a member that the reporter sees as
  down or in an unhealthy state for ten minutes. A healthy member can
  spend longer than this in initial sync.
- `IdrMongodbReplicationLagging` fires when a secondary's last applied
  operation is more than a minute behind the primary's for ten minutes.
  This comparison stays quiet when an idle set is in sync.

Give a delayed secondary a fixed `idr.mesh.instanceName`. IDR
subtracts the delay in `memberSettings.<name>.secondaryDelaySecs` before
checking lag. For example, a 3600-second delay uses the group
`idr-mongodb-delayed-3600` and the label `idr_mongodb_delay_seconds="3600"`.
When changing an existing member's delay with `rs.reconfig()`, update
`memberSettings` to match. Reserve `idr_mongodb_delay_seconds` and
`exported_member_idx` when choosing telemetry labels.

The `diagnosticdata` collector adds the server's own metrics, bringing the
total to about 7000 series per member. The optional `pbm` collector reports
backup agents and snapshots. It gives the monitoring login read access to
PBM's configuration, including the storage credentials.

For scheduled backups, route the metrics of all data members of the
scheduling replica set to the same Mimir tenant. IDR monitors the backup
job independently of the MongoDB exporter. The lease holder applies the
PBM configuration and waits for the logical backup to finish.

- `IdrMongoDBBackupMissed` reports a scheduled backup still outstanding
  after 15 minutes, including a run skipped while the lease was undecided.
- `IdrMongoDBBackupFailed` reports a failed or interrupted backup attempt.
- `IdrMongoDBBackupSlow` reports an attempt running for over an hour.

A later success on any member clears a failure or miss. These alerts cover
about a day after the scheduled run. Reserve `idr_mongodb_cluster` for the
replica set's mesh prefix when choosing telemetry labels. Check the
journals of `history-<role-id>-backup` on the data members.

The machine template imports `modules.nixos.mongodb`, which keeps the
job's status across root resets. For `history-<role-id>` the status lives in
`/var/lib/private/idr-mongodb-history-<role-id>-backup`. To place it on a separate
volume, use [`idr.dataDirs.backupStatus`](../systemd/README.md#data-directories-of-modular-services).

Verify the backup and oplog ranges before relying on them. The
administration wrapper enters the member's network and supplies PBM's
credentials.

```console
# idr-mongodb history-<role-id> pbm status
# idr-mongodb history-<role-id> pbm list
```

Stop applications before restoring. Select a snapshot from the list
or a timestamp within a continuous PITR range. For example, restore
the messages collection to the named snapshot with

```console
# idr-mongodb history-<role-id> pbm restore 2026-12-14T20:45:51Z --ns=history.messages --wait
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
to return to health before changing another. Use
`idr-mongodb history-<role-id>` to open the shell. Set the feature
compatibility version explicitly after validating the new binaries and
their clients.

### Team access

Use an Envoy ingress with a TLS listener named `mongodb` and a
[step-ca](../step-ca/README.md) group certificate. Each person also
authenticates with a database login.

```nix
# In the history service
idr.mongodb = {
  users.alice = {
    password = {sopsFile = ./alice.enc.json; key = "password"; generate.password = {}; rotate = null;};
    roles = [{role = "read"; db = "history";}];
  };
  gateways.public = {
    ca = ./ca-root.crt;
    groups = ["analysts"];
  };
};
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress.enc.json; key = "psk";};
  ingress.certificates = [top.config.idr.secrets."history-${meta.id}".certificate];
};
```

Import the `history` service's `idr.mongodb.gateways.public.module` in the
ingress service. Use `directConnection=true` for a replica set through this
listener. The ingress selects the writable primary for new connections.
Use the router service's gateway for a sharded deployment.
