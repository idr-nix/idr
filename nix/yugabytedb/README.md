## YugabyteDB

Run a [YugabyteDB](https://docs.yugabyte.com/) cluster as one service on
the [service mesh](../mesh/README.md). Every node runs a tablet server; the
nodes selected by `masters` also run a master. Applications are mesh peers of
the cluster: each imports a module that the cluster offers for it, and
reaches YSQL on port 5433, and YCQL on 9042 when allowed, as a role of its
own, without a password.

Import `inputs.idr.modules.service.yugabytedb` into the cluster's service.
It runs IDR's `yugabyte_2026_1` package, and the role installs
`idr-yugabytedb`, which runs upstream's programs on a node.

### A cluster

Define the cluster's service in a role of its own. Set its mesh ID and a PSK
shared by its nodes, and give each node a data directory on a ZFS dataset,
as [data directories](../systemd/README.md#data-directories-of-modular-services)
describe. The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/orders-db/flake-module.nix
idr.meta.roles.orders-db.ordersDbId = "aaaaaaaaaaaa";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";
```

```nix
# nix/role/orders-db/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.orders-db;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the orders database";

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-yugabytedb];
    disko.devices.zpool.p1.datasets."orders-db-${meta.id}".type = "zfs_fs";

    system.services."orders-db-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.yugabytedb];
      idr.mesh.id = meta.ordersDbId;
      idr.mesh.peers.${meta.ordersDbId}.psk = {sopsFile = ./cluster-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.dataDirs.default = {
        path = "/p1/orders-db-${meta.id}";
        requiredMount = true;
      };
      idr.yugabytedb = {
        masters = 3;
        quorumCheckTimeoutSeconds = 10;
        replicaCatchUpSeconds = 120;
        clients.shop = {
          meshId = top.self.idr.meta.roles.shop.shopId;
          psk = {sopsFile = ./shop-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        backup.schedule = "daily";
      };
    };
  };
}
```

```nix
# nix/machine/db/configuration.nix
idr.roles.${top.self.idr.meta.roles.orders-db.name}.enable = true;
```

Keep each [generated PSK](../secrets/README.md#generate-a-sops-value) in a SOPS file of its own.
Deploy the same machine configuration on three VMs, each with its own
empty disk and network address. Each VM generates its own mesh name. The
nodes wait for three members, agree on the masters and start the cluster.
A deployment can finish while its node still
[waits for peers](../mesh/README.md#health-checks-and-rolling-restarts).
A single VM can run a cluster with `masters = 1;`.

The mesh keeps the selected names in the
[shared value](../mesh/README.md#shared-values) `yb-masters` across restarts,
even when every VM stops. Each node also saves them with its data and
restores a lost record, as after the mesh's etcd was rebuilt. Keep the same
master count. When moving a database to another VM, move
`instance-name.json` with it, here in `/p1/orders-db-<role-id>`. The mesh
address can change.

To add tablet servers, deploy more VMs with the same configuration and
empty disks. A fresh VM gets a new identity. To [replace a master](#machines),
give the VM the lost master's mesh name.

Choose an odd number of masters, usually three or five. A majority must
run for the cluster to work.

### A single node outside the mesh

Give the node its own private namespace. The master and tablet server
listen on IPv6 loopback there. Some internal ports allow unauthenticated
access, so share only YSQL with the application through a
[socket proxy](../network/README.md#proxy-individual-sockets).

```nix
# In the orders-db role, in place of the service above
{
  idr.network.namespaces = {
    "orders-db-${meta.id}" = {};
    "shop-${top.self.idr.meta.roles.shop.id}".links."orders-db-${meta.id}".proxies.ysql = {
      listen = "[::1]:5433";
      target = "[::1]:5433";
    };
  };
  system.services."orders-db-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.yugabytedb];
    idr.network.join = "orders-db-${meta.id}";
    idr.dataDirs.default.path = "/persist/orders-db-${meta.id}";
    idr.yugabytedb = {
      ysql = {
        roles.shop.password = {sopsFile = ./shop.enc.json; key = "password";};
        databases.shop = {};
      };
      backup.schedule = "daily";
    };
  };
}
```

The application in the `shop` role's namespace connects to `::1` on port 5433
with the role and database `shop` and the password from the secret. The node
runs one master and takes its own scheduled backups. The `clients` and
`gateways` options use mesh addresses and require the mesh.

### Replica placement

To spread replicas over three zones, give the role a `location` option.
Set it to `dc.eu.a`, `dc.eu.b` and `dc.eu.c` on the three machines and use
these settings in the role.

```nix
# nix/role/orders-db/nixos-module.nix, in the orders-db service
idr.yugabytedb = {
  masters = 3;
  inherit (cfg) location;
  placement = "dc.eu.a,dc.eu.b,dc.eu.c";
};
```

`location` is the node's cloud, region and zone, and `placement` the zones
that keep a replica of each tablet, as upstream's
[`modify_placement_info`](https://docs.yugabyte.com/stable/admin/yb-admin/#modify-placement-info)
takes them. Here each zone keeps one of three replicas, so the cluster keeps
serving when a machine or a zone fails. The number of replicas is the
master's flag `replication_factor`, by default the number of masters, up to
three.

### Applications

An application's service imports the module that the cluster has for its
client, from any machine that runs the cluster:

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
  ordersDb = top.self.nixosConfigurations.db.config.system.services."orders-db-${top.self.idr.meta.roles.orders-db.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop";

  config = lib.mkIf cfg.enable {
    system.services."shop-${meta.id}" = {
      imports = [
        ordersDb.idr.yugabytedb.clients.shop.module
      ];
      idr.mesh.id = meta.shopId;
      process.argv = [(lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.shop)];
      systemd.service.serviceConfig.DynamicUser = true;
    };
  };
}
```

The shop's main unit gets `PGHOST=<cluster id>.mesh`, `PGPORT=5433`,
`PGUSER=shop` and `PGDATABASE=shop`, which libpq and most PostgreSQL drivers
read. The cluster creates the role `shop`, with `LOGIN`, and the database
`shop`, which the role owns, and admits the role from the shop's mesh
addresses to its database and those that it owns: there is no password to
keep or rotate.
`<cluster id>.mesh` resolves to the nodes that are ready; YugabyteDB's smart
drivers reach the other nodes that they discover, which are the shop's peers
too.

A client that uses another client's database, such as a reporting service
on the shop's, sets `database = "shop"`, and the database's
[`sql`](#roles-databases-and-sql) grants it what it needs.

For the service's other units, and for a driver that takes its settings in
another form, read `config.idr.yugabytedb-client.shop`: `host`, `port`,
`user`, `database`, `url`, `ycqlPort` and `environment`. A further unit reaches the
cluster when it runs in the service's workload:

```nix
# In the shop service, written as {config, ...}: { ... }
idr.mesh.units = ["migrate"];
systemd.services.migrate.environment = config.idr.yugabytedb-client.shop.environment;
```

Set `ycql = true` on a client that also uses YCQL. YCQL keeps upstream's
default of no authentication, so such a client has every right there.

```nix
# nix/role/events/flake-module.nix
idr.meta.roles.events.eventsId = "cccccccccccc";

# nix/role/orders-db/nixos-module.nix, in the orders-db service
idr.yugabytedb.clients.events = {
  meshId = top.self.idr.meta.roles.events.eventsId;
  psk = {sopsFile = ./events-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ycql = true;
};
```

A client in another project imports the module from that project's input.
The cluster's role then declares the client's mesh ID in its own metadata,
and the PSK's source lists the client's machines in `recipientMachines`.

### Roles, databases and SQL

Declare further roles and databases, and SQL that sets up a database, in
the cluster's service:

```nix
# nix/role/orders-db/nixos-module.nix, in the orders-db service
idr.yugabytedb = {
  ysql.roles.report = {
    password = {sopsFile = ./report.enc.json; key = "password"; generate.password = {}; rotate = null;};
    options."CONNECTION LIMIT" = 5;
  };
  ysql.databases.shop = {
    options.colocation = true;
    sql = ''
      CREATE EXTENSION IF NOT EXISTS pgcrypto;
      GRANT CONNECT ON DATABASE shop TO report;
      ALTER DEFAULT PRIVILEGES FOR ROLE shop IN SCHEMA public GRANT SELECT ON TABLES TO report;
    '';
  };
};
```

Each node applies the roles and databases when it starts and when a
deployment changes them: it creates the roles and databases that are
missing, applies each role's `options` and `password`, and runs each
database's `sql` as the superuser. While a cluster forms, one node does
this, and clients reach the cluster once it is done. `sql` runs again each
time, so write it to succeed on its own result, as the `IF NOT EXISTS` forms
do. A database belongs to the role of its name unless `owner` names another
one. A client's role owns its database, so its migrations create and grant
what they need, and the client also reaches every other database that its
role owns. A database's `options` apply only when it is created: decide on
`colocation`, which keeps the database's small tables together, before the
first deployment. A role or client removed from the configuration loses its
login and password; what it owns stays, and so do databases.

A role with a `password` logs in from the cluster's mesh peers, such as a
client's workload or a service that the cluster's service
[lets in](../mesh/README.md#firewall) on TCP port 5433, by upstream's line
`host all all all scram-sha-256`.

### Team access

People reach YSQL on any node through an
[ingress](../envoy/README.md#gateways), which ends their TLS, and give an
access token of the [identity provider](../authelia/README.md) as their
password. YSQL's `jwt` method checks it against the provider's keys, which
it fetches at each login, and lets its groups choose the role:

```nix
# nix/role/orders-db/nixos-module.nix, in the orders-db service
idr.yugabytedb = {
  ysql.roles.analysts.options.LOGIN = true;
  ysql.databases.shop.sql = ''
    GRANT SELECT ON ALL TABLES IN SCHEMA public TO analysts;
    ALTER DEFAULT PRIVILEGES FOR ROLE shop IN SCHEMA public GRANT SELECT ON TABLES TO analysts;
  '';
  gateways.public.hba = [''shop analysts jwt map=idp jwt_jwks_url=https://auth.example.com/jwks.json jwt_issuers=https://auth.example.com jwt_audiences=yugabyte jwt_matching_claim_key=groups''];
  # The group analysts logs in as the role analysts.
  settings.tserver.ysql_ident_conf_csv = ["idp analysts analysts"];
};
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
  # The role declares ysql.example.com's certificate in its flake-module.nix.
  ingress.certificates = [top.config.idr.secrets."ysql-${meta.id}".certificate];
};
# The provider's keys, behind the same ingress.
idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
```

The ingress also lets the database reach its HTTPS port, for the provider's keys:

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.orders-db.ordersDbId}.inbound.https = {proto = "tcp"; port = 443;};
```

The ingress publishes port 5432 and has a listener `postgresql` on it,
with the TLS inspector and a server-name matcher, as its `https` listener in
[Envoy's example](../envoy/README.md#example-an-ingress-for-a-public-status-page).
Authelia's client `yugabyte` is public, with the redirect URI
`http://127.0.0.1:18581/callback`, the audience `yugabyte`,
`requested_audience_mode = "implicit"`, JWT access tokens and a claims
policy that puts `groups` in them. A person takes a
token with `idr-oidc-login` and connects with psql 17 or later, whose direct
SSL the ingress takes:

```console
$ (umask 077; idr-oidc-login --issuer https://auth.example.com --client-id yugabyte --scope groups --json \
    | jq -r '"ysql.example.com:5432:*:*:" + .access_token' > ~/.config/ysql.pgpass)
$ PGPASSFILE=~/.config/ysql.pgpass psql "host=ysql.example.com sslmode=verify-full sslrootcert=system sslnegotiation=direct dbname=shop user=analysts"
```

Sessions last beyond the token; a new login takes a new one.

### Settings

`settings.master` and `settings.tserver` are the flags of yb-master and
yb-tserver, by name:

```nix
# nix/role/orders-db/nixos-module.nix, in the orders-db service
idr.yugabytedb.settings = {
  master.replication_factor = 5;
  tserver = {
    ysql_max_connections = 500;
    ysql_pg_conf_csv = ["log_min_duration_statement=1000"];
  };
};
```

A list is one CSV value, as the flags ending in `_csv` take. A
[secret](../secrets/README.md#secrets-in-module-options) in place of a value
or of a list's element stands for its file's content, which never enters
the Nix store. The module sets the flags of addresses, directories and
placement, which change only with `lib.mkForce`; it also logs to the
journal, turns off upstream's call home, turns on YSQL authentication and
has YSQL write its messages in English, which the redaction of secrets in
forwarded log entries relies on.

A change of `ysql_hba_conf_csv` or `ysql_ident_conf_csv` applies without a
restart. The tablet server reads these rules from a private file, so a
secret in a rule stays out of command arguments. The two lists apply
separately: if YSQL cannot read one, the reload fails and that list's old
rules stay in force, while a valid change of the other applies. The reload
also fails while YSQL does not answer, as without a quorum: run `systemctl
reload <service>` once it does. The client rules and the rule denying
network access to the superuser `yugabyte` precede your `ysql_hba_conf_csv`
entries. Other flag changes restart the nodes in turn.

### Changes and upgrades

The nodes restart one at a time, each once all other nodes are ready, as
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
describe. A node is ready when its tablets are up, YSQL and YCQL answer, and
its master, if any, leads or follows the leader.

With at least three masters and a replication factor of at least three, the
default `rolling.restartCheck` asks YugabyteDB whether the tablet server and
any master restarting with it can stop safely. A master that leads hands
over to a successor before stopping. The restart waits up to
`replicaCatchUpSeconds` for replicas that lag. Increase
`quorumCheckTimeoutSeconds` if the masters need longer to gather the tablet
reports. Deploy changes while all nodes run. A failed check cancels the
restart and leaves the node running.

If you allow more than one unavailable node, set
`idr.mesh.rolling.maxConcurrency = 1` so that two checks cannot both count a
replica that is about to stop.

A new release, as after `idr-update-packages yugabyte_2026_1` and an update
of the IDR input, restarts each node's master and tablet server together,
node by node. New features of the release stay off until you finalize the
upgrade, once every node runs it; until then, deploying the previous
release rolls it back.

```console
# idr-yugabytedb orders-db-<role-id> yb-admin finalize_upgrade
```

The module does not upgrade YSQL to a new major version of PostgreSQL:
[upstream's procedure](https://docs.yugabyte.com/stable/manage/ysql-major-upgrade-local/)
upgrades every master before the first tablet server, and the module
restarts each node's master and tablet server together.

### Monitoring

With a [telemetry collector](../telemetry/README.md), route the metrics of
all nodes of a cluster to the same [Mimir tenant](../mimir/README.md#rules-and-alerts).
The [default alerts](../telemetry/README.md#alerts) report tablets without
a leader for two minutes or with too few replicas for five minutes. They
also report missing or stale metrics and name any component whose metrics
the node cannot read.

`IdrYugabyteDBConfigurationPending` in `idr-yugabytedb-operations` names a
node that has spent over 15 minutes applying roles, databases, SQL or
replica placement. The wait includes retries. For the example above, check
`journalctl -u orders-db-<role-id>-reconcile`.

### Backups

With `backup.schedule`, the node that holds the service's mesh lease
`backup` dumps the roles into `globals.sql` and each database into a file of
its name, in a set of the time it started, in `backups/` of its data
directory. Each node keeps its newest `backup.keep` sets, 7 by default.
[Backups](../backup/README.md) of the machines' ZFS datasets carry them
off-site.

If a node was off at the scheduled time, its timer fires at startup.
Once YSQL answers, the node waits up to 30 seconds for the mesh to report
who holds the lease. If no decision arrives, the node skips that run.
Starting the backup unit by hand takes no dump.

With [monitoring](#monitoring), the backup alerts follow the cluster
across lease changes. On a standalone node they name the machine and
service. Check `journalctl -u orders-db-<role-id>-backup` on the nodes of
the cluster.

- `IdrYugabyteDBBackupMissed` reports a scheduled dump still outstanding
  after 15 minutes, for example when no node learned who held the lease.
- `IdrYugabyteDBBackupFailed` reports a failed or interrupted dump.
- `IdrYugabyteDBBackupSlow` reports a dump running for over an hour.

Only a complete set, published after all the dumps finish, counts as a
success. A later success on any node clears a failure or miss. These alerts
cover about a day after the scheduled run. Reserve `idr_yugabytedb_cluster`
for the cluster's mesh prefix when choosing telemetry labels.

For a dump on demand, as before an upgrade, run `ysql_dump` through
`idr-yugabytedb`:

```console
# idr-yugabytedb orders-db-<role-id> ysql_dump --create --include-yb-metadata -f /p1/orders-db-<role-id>/shop.sql shop
```

To restore a database, stop its applications and choose a backup set.
This example uses the December 9 backup on `db-2`.

```console
# ls /p1/orders-db-<role-id>/data/backups/
2026-12-08T00:00:00Z  2026-12-09T00:00:00Z
```

On a new cluster, restore the roles from `globals.sql` first. Let `ysqlsh`
continue past errors for roles that already exist, including `yugabyte`.
Check the output for any other errors and resolve them before restoring
the databases.

```console
# idr-yugabytedb orders-db-<role-id> ysqlsh -X -f /p1/orders-db-<role-id>/data/backups/2026-12-09T00:00:00Z/globals.sql
```

Drop `shop` if it exists, then restore it from the same backup set. Stop
on the first error in the database dump.

```console
# idr-yugabytedb orders-db-<role-id> ysqlsh -c 'DROP DATABASE IF EXISTS shop'
# idr-yugabytedb orders-db-<role-id> ysqlsh -v ON_ERROR_STOP=1 -f /p1/orders-db-<role-id>/data/backups/2026-12-09T00:00:00Z/shop.sql
```

The dumps cover YSQL only. They omit YCQL keyspaces. Snapshots of the data
directory while a node runs are not consistent. For point-in-time recovery,
add a snapshot schedule with `yb-admin create_snapshot_schedule`.

### Machines

A master that loses its data can rejoin a running majority under its
original mesh name. To replace its VM, first make sure the old VM is off
and cannot start again. On a surviving node, check that a majority of the
masters are `ALIVE` and one is `LEADER`.

```console
# idr-yugabytedb orders-db-<role-id> yb-admin list_all_masters
```

The lost master's name is the part before the first dot in its
`RPC Host/Port` column. Restore `instance-name.json` on the replacement's
empty dataset before its first boot with the database role. If the file
was lost, recreate it as root with that name in place of `<name>`.

```console
# echo '{"version":1,"state":"<name>"}' | install -m 0600 /dev/stdin /p1/orders-db-<role-id>/instance-name.json
```

Start the replacement with the same configuration. It takes the lost
master's place and becomes ready after it catches up.

Upstream replaces the replicas of a node that stays away for the tablet
servers' `follower_unavailable_considered_failed_sec`, 15 minutes by
default, on the other nodes where the placement allows it, or on the node
that replaces it. Until then each tablet still counts the lost replica.

After replacing a node, wait for `list_all_masters` to show all configured
masters `ALIVE`. On a running node, check replication using the leader's
full host name from that list in place of `<leader-host>`.

```console
# nsenter --target "$(systemctl show -P MainPID orders-db-<role-id>.service)" --mount --net -- \
    curl -fsS --noproxy '*' 'http://<leader-host>:7000/api/v1/health-check'
```

Before a deployment that restarts nodes, wait for a response with no
`error` and an empty `under_replicated_tablets` array. An earlier restart
can take tablets below a majority.

To retire a tablet server that runs no master, move its tablets away
first and remove the machine once the move is complete. Its tablet server
appears as `DEAD` in the masters' list a minute later. Remove it there
and take its address off the blacklist so that another server can use it.

```console
# idr-yugabytedb orders-db-<role-id> yb-admin list_all_tablet_servers
# idr-yugabytedb orders-db-<role-id> yb-admin change_blacklist ADD <address>:9100
# idr-yugabytedb orders-db-<role-id> yb-admin get_load_move_completion
# idr-yugabytedb orders-db-<role-id> yb-admin remove_tablet_server <uuid>
# idr-yugabytedb orders-db-<role-id> yb-admin change_blacklist REMOVE <address>:9100
```

### Administration

Run `idr-yugabytedb <service> <program> [arguments]` as root on a machine
of the cluster, with the name of the service in `system.services`. It runs
the program of the node's release: `yb-admin` with the cluster's masters
and `yb-ts-cli` with the node's tablet server, in the node's mesh network,
and `ysqlsh`, `ysql_dump` and `ysql_dumpall` as the superuser `yugabyte`
over the node's socket.

```console
# idr-yugabytedb orders-db-<role-id> yb-admin get_universe_config
# idr-yugabytedb orders-db-<role-id> ysqlsh -c 'SELECT * FROM yb_servers()'
```
