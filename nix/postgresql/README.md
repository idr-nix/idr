## PostgreSQL

A PostgreSQL cluster runs as a service on the [service mesh](../mesh/README.md).
[Patroni](https://patroni.readthedocs.io) uses a dedicated
[mesh etcd service](../etcd/README.md#mesh-members) to elect the primary.
It copies the database to replicas and fails over to one of them when
needed. PostgreSQL recognizes application clients by their mesh addresses
without a password. [pgBackRest](https://pgbackrest.org) archives the WAL
and backs up the cluster.

Import `inputs.idr.modules.service.postgresql` in the database service.
Patroni connects directly to ready instances of the etcd service at
`<etcd.meshId>.mesh:<etcd.port>`. The client port defaults to 2379.
The host etcd cluster handles mesh discovery separately.

### A database for an application

The `shop-db` role runs the database and the `shop` role runs the
application that uses it. Enable `shop-db` on one machine for a single
instance or on three for a highly available cluster. Set the initial etcd
member count accordingly before the first deployment. The roles declare their
services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/shop-db/flake-module.nix
idr.meta.roles.shop-db.shopStoreId = "aaaaaaaaaaaa";
idr.meta.roles.shop-db.shopDbId = "cccccccccccc";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";
```

```nix
# nix/role/shop-db/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop-db;
  cfg = config.idr.roles.${meta.name};
  storeKey = {sopsFile = ./store-client.enc.json; key = "psk"; generate.wireguard.psk = true;};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop database";

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets."shop-db-${meta.id}".type = "zfs_fs";
    environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-postgresql];

    disko.devices.zpool.p1.datasets."shop-store-${meta.id}".type = "zfs_fs";
    system.services."shop-store-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.etcd];
      idr.dataDirs.default = {path = "/p1/shop-store-${meta.id}"; requiredMount = true;};
      idr.mesh = {
        id = meta.shopStoreId;
        peers.${meta.shopStoreId}.psk = {sopsFile = ./store-members.enc.json; key = "psk"; generate.wireguard.psk = true;};
        peers.${meta.shopDbId} = {
          psk = storeKey;
          inbound.client = {proto = "tcp"; port = 2379;};
        };
      };
      idr.etcd = {
        mode = "mesh";
        initialMembers = 3;
        clusterToken = "shop-store-1";
      };
    };

    system.services."shop-db-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.postgresql];
      idr.mesh.id = meta.shopDbId;
      idr.mesh.peers.${meta.shopStoreId}.psk = storeKey;
      # Replication and Patroni's API between database members.
      idr.mesh.peers.${meta.shopDbId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.dataDirs.default = {
        path = "/p1/shop-db-${meta.id}";
        requiredMount = true;
      };
      idr.postgresql = {
        package = pkgs.postgresql_18;
        etcd.meshId = meta.shopStoreId;
        exporter = {enable = true; port = 9187;};
        clients.shop = {
          meshId = top.self.idr.meta.roles.shop.shopId;
          psk = {sopsFile = ./shop.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
      };
    };
  };
}
```

```nix
# nix/machine/db-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.shop-db.name}.enable = true;
```

The example bootstraps three etcd instances. For a single machine set
`initialMembers = 1` before the first start. Keep that value fixed when
adding machines. IDR [generates](../secrets/README.md#generate-a-sops-value) a separate PSK for each link.
`clients.shop` gives the shop the login role `shop` and the database `shop`,
which that role owns. `package` sets the major version of the data, so that
an update of nixpkgs never changes it.

The mesh encrypts connections to the store. The example grants its client
port only to the database service. Without etcd authentication any peer
admitted to that port has full access to the store. For an authenticated
store, set `idr.postgresql.patroni.settings.etcd3.username` and `password`
using the cluster's account and a secret reference. For HTTPS, set
`protocol = "https"` and `cacert` under the same settings. The certificate
must cover the etcd service's mesh name.

For a cluster using the former host proxy, remove the machine-level
`modules.nixos.postgresql` import and the PostgreSQL grant from the host
RBAC configuration after migrating. Replace the old endpoint list with
`idr.postgresql.etcd.meshId` and the mesh peer declaration above. Move any
required authentication and TLS settings to `patroni.settings.etcd3`.

PostgreSQL marks the etcd peer as a [mesh dependency](../mesh/README.md#health-checks-and-rolling-restarts)
by default. When the store is unavailable, the switch queues the database
start or restart without waiting for Patroni to become ready.

Changing the endpoint does not transfer Patroni's state. Stop all database
members before moving the state under
`/idr/postgresql/<mesh IPv6 prefix>/<PostgreSQL mesh ID>/` and keep them
on the same store to avoid conflicting leader elections.

The first member to start creates the cluster. The others copy it. Each
new VM can use the same configuration with its own empty dataset. Patroni
uses the [mesh instance name](../mesh/README.md#named-instances) unless
you set `idr.postgresql.patroni.settings.name` explicitly.
Keep `/p1/shop-db-<role-id>/instance-name.json` with
`/p1/shop-db-<role-id>/data/pgdata` across reboots, on a dataset as here or
under `/persist` (see [persistent data](../preset/README.md#persistent-data)):
the default machine deletes everything else at boot.

In the application's role, import the module that the database offers for
it. Take it from any machine that enables the database role:

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
  shopDb = top.self.nixosConfigurations.db-1.config.system.services."shop-db-${top.self.idr.meta.roles.shop-db.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop";

  config = lib.mkIf cfg.enable {
    system.services."shop-${meta.id}" = {config, ...}: {
      imports = [
        shopDb.idr.postgresql.clients.shop.module
      ];
      idr.mesh.id = meta.shopId;
      idr.postgresql-client.shop.replicas = {
        enable = true;
        port = 5433;
        maxLag = "16MB";
        fallbackToPrimary = true;
      };
      # Optional: a pool of connections
      idr.postgresql-client.shop.pgbouncer = {
        enable = true;
        exporter.enable = true;
      };
      process.argv = [(lib.getExe pkgs.shop)];
      systemd.service = {
        serviceConfig.DynamicUser = true;
        # For a driver that takes a URL, beside libpq's environment
        environment.DATABASE_URL = config.idr.postgresql-client.shop.url;
      };
    };
  };
}
```

The shop's main unit gets libpq's environment: `PGHOST=localhost`,
`PGPORT=5432`, and `PGDATABASE` and `PGUSER` `shop`. There Envoy, in the
shop's own workload, takes the connections to the cluster's primary. They
need no password and no TLS: the mesh encrypts them, and the database
recognizes the shop by its mesh address, which only instances of the shop's
service have. Other drivers take the same values from
`config.idr.postgresql-client.shop` in the service module: `host`, `port`,
`database`, `user` and `url`. A service that imports the modules of several
clusters, with client names that differ among them, sets the variables
itself from their `environment`, and gives each Envoy a port of its own in
`idr.postgresql-client.<name>.port`.

The module marks the cluster as a [mesh dependency](../mesh/README.md#health-checks-and-rolling-restarts)
of the shop by default. While a member of the cluster is not ready, a
deployment starts or restarts the shop without waiting for it.

For reads that tolerate replication lag, use `replicas.url` or the same
host, database and user with `replicas.port`. The same Envoy balances new
connections across replicas passing Patroni's `/replica?lag=16MB` check.
When none qualifies, new connections reach the primary unless
`fallbackToPrimary` is false. A recovered replica takes new connections
again. The reader port bypasses PgBouncer. Keep writes, migrations and
reads that must reflect a preceding write on the primary.

For an application that opens many short connections, `pgbouncer.enable`
puts [PgBouncer](https://www.pgbouncer.org) in front of Envoy, at port
6432, where the variables and `url` then lead. It pools the connections by
transaction; `pgbouncer.settings` takes its
[configuration](https://www.pgbouncer.org/config.html) by section, as
`pgbouncer.pool_mode = "session"`. `port` stays Envoy's, for what needs a
session of its own, such as migrations that take advisory locks. PgBouncer
closes sessions that are still open ten seconds after it is told to stop.

With `pgbouncer.exporter.enable`, the [telemetry collector](../telemetry/README.md)
reads each pool's waiting client count and oldest wait from
`127.0.0.1:9127/metrics` in the application's namespace. Use
`pgbouncer.exporter.port` to give each pool a separate port. The exporter
uses a dedicated read-only PgBouncer console login. Leave PgBouncer
authentication to IDR. Switching the exporter on or off replaces the pool
and restarts the application. A change to only the exporter's port restarts
the exporter alone. Alerts cover sustained waits, failed
statistics collection and slow or CPU-intensive scrapes.

With [rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts),
a deployment that changes Envoy or PgBouncer restarts the application by
turns, and each replica keeps its connections until its turn. A change of
only the helper units' own settings, such as `LimitNOFILE`, waits for the
application's next restart. Without rolling restarts, a changed Envoy
restarts at once and the application has to reconnect, while a new PgBouncer
version restarts the application too.

To run the application in another project, take the database's project as an
input, declare the application's mesh ID in the database role's metadata and
list the application's machines in the PSK's `recipientMachines`.

### High availability

Enable the role on more machines:

```nix
# nix/machine/db-2/configuration.nix, and likewise db-3
idr.roles.${top.self.idr.meta.roles.shop-db.name}.enable = true;
```

Patroni elects one primary; the others replicate it. By default one replica
is synchronous: Patroni promotes only that replica, so a failover keeps every
acknowledged commit, and without a replica the primary writes alone. In
failsafe mode the primary also keeps writing while etcd is unreachable, as
long as it reaches every member.

The database's `<id>.mesh` resolves to the members that are ready: the
primary, and replicas within 16 MB of it. A client's Envoy asks each of them,
through Patroni's API, whether it is the primary, and moves the client's new
connections within seconds of a failover; those to the former primary end.

A deployment restarts the members one at a time, each once the others are
ready. A stopping primary hands over to the synchronous replica.

During bootstrap or recovery, a deployment can finish while a member waits
for etcd or another member.
[Rolling deployments](../mesh/README.md#health-checks-and-rolling-restarts)
of a healthy cluster wait for the restarted member to become ready.

To replace one of the three machines, enable the role on the new one and
wait until `idr-postgresql shop-db-<role-id> patronictl list` shows it
streaming. Roles that take the cluster's modules from the old machine, as
from `db-1` above, must take them from another one before you disable it.

The role also runs a [mesh etcd member](../etcd/README.md#identical-vms).
On an authorized client of `shop-store`, set `ETCDCTL_ENDPOINTS` to
`http://<id>.mesh:2379` with the store's mesh ID. Run
`etcdctl member list -w table` and match `NAME` to the `state` field of
`/p1/shop-store-<role-id>/instance-name.json` on the old and new machines.
Record the old member's `ID` and wait for the new member's `IS LEARNER` to be
`false`.

Disable the role on the old machine. Its datasets stay until you destroy
them. While all three remaining voters are online, retire the stopped
member with `etcdctl member remove <old-id>` against `shop-store`. Until
then, quorum requires three votes out of four. Confirm the list shows only
the three remaining voters before restarting or replacing another machine.

### A standalone database outside the mesh

In a private namespace PostgreSQL runs directly, without Patroni or etcd.
Use a dedicated persistent directory and connect applications in the same
namespace to `localhost` with a password:

```nix
# In the shop role
idr.network.namespaces."shop-${meta.id}" = {};
system.services."shop-db-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.postgresql];
  idr.network.join = "shop-${meta.id}";
  idr.dataDirs.default.path = "/persist/shop-db-${meta.id}";
  idr.postgresql = {
    package = pkgs.postgresql_18;
    roles.shop.password = {sopsFile = ./db.enc.json; key = "shop";};
    databases.shop = {};
    patroni.settings.postgresql.pg_hba = [
      "host shop shop 127.0.0.1/32 scram-sha-256"
      "host shop shop ::1/128 scram-sha-256"
    ];
  };
};
```

For no TCP listener set `settings.listen_addresses = ""`. The service's
own user has local administrative access through its socket, including
with `idr-postgresql shop-db-<role-id>`. Keep the standalone database in
`/persist/shop-db-<role-id>/data/standalone`. Move between standalone and
clustered setups by dump and restore into a fresh directory. For a major
upgrade stop this one service, run the same `upgrade` command and deploy
again.

### Roles, databases and settings

```nix
# nix/role/reports/flake-module.nix
idr.meta.roles.reports.reportsId = "dddddddddddd";

# nix/role/shop-db/nixos-module.nix, in the shop-db service
idr.postgresql = {
  package = pkgs.postgresql_18;
  extraPlugins = server: [server.pkgs.pgvector];
  settings = {
    max_connections = 200;
    shared_preload_libraries = ["pg_stat_statements"];
    work_mem = "16MB";
  };
  databases.shop = {
    extensions = ["vector" "pg_stat_statements"];
    access.reports = "read";
    sql = ''
      CREATE SCHEMA IF NOT EXISTS reports AUTHORIZATION reports;
    '';
  };
  clients.reports = {
    meshId = top.self.idr.meta.roles.reports.reportsId;
    psk = {sopsFile = ./reports.enc.json; key = "psk"; generate.wireguard.psk = true;};
    database = "shop";
  };
  roles.shop.options."CONNECTION LIMIT" = 50;
};
```

```nix
# nix/role/shop-db/nixos-module.nix, in options.idr.roles.${meta.name}: the
# memory of one member alone
sharedBuffers = lib.mkOption {
  type = lib.types.nullOr lib.types.str;
  default = null;
  description = "PostgreSQL's shared_buffers on this machine.";
};

# In the shop-db service
idr.postgresql.patroni.settings.postgresql.parameters.shared_buffers = lib.mkIf (cfg.sharedBuffers != null) cfg.sharedBuffers;
```

```nix
# nix/machine/db-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.shop-db.name}.sharedBuffers = "8GB";
```

The primary applies the roles and databases when it takes over, when a
deployment changes them, and hourly. It creates missing roles and databases,
applies each role's `options` and `password`, and runs each database's
`extensions`, `access` and `sql` as the superuser.

Declaring an existing role gives IDR control of its attributes and password.
IDR preserves its comment and unrelated memberships. It revokes memberships
removed from `memberOf` or `access`. It records what it manages in the
`idr_postgresql` schema of the `postgres` database.

`access` lets a role read or write every table in the database, including
those its owner creates later. `sql` runs again each time, so write it to
succeed on its own result, as the `IF NOT EXISTS` forms do. What it grants
stays until it revokes it.

A database belongs to the role of its name unless `owner` names another
one. A client's role owns its database, so its migrations create and grant
what they need, and the client also reaches every other database that its
role owns, as one that `databases.shop_cache.owner = "shop"` declares. A
role or client removed from the configuration loses its login and password;
what it owns stays, and so do databases and extensions.

Use `extraPlugins` to add extensions from the selected PostgreSQL version.
Modules can each contribute packages to the same server.

`settings` apply to every member at once, without a restart. A parameter
that PostgreSQL reads only at start, as `max_connections`, waits: Patroni
marks the members as pending a restart. Once
`idr-postgresql shop-db-<role-id> patronictl list` shows the pending restart
on each affected member, run
`idr-postgresql shop-db-<role-id> patronictl restart <id> --pending` with the
database's mesh ID, or let the next deployment that restarts the members do
it. A change through `patronictl edit-config` lasts until the primary applies
the declaration again. It does so on takeover, on a deployment that changes
the declaration and on a restart of its `shop-db-<role-id>-apply`. Only
`pause` stays.

A role with a `password` logs in from the cluster's mesh peers, such as a
client's workload, where a `pg_hba` line lets it authenticate by password:

```nix
# nix/role/shop-db/nixos-module.nix, in idr.postgresql of the shop-db service
roles.analyst.password = {sopsFile = ./analyst.enc.json; key = "password"; generate.password = {}; rotate = null;};
databases.shop.access.analyst = "read";
patroni.settings.postgresql.pg_hba = ["host shop analyst all scram-sha-256"];
```

### Team access

People reach the primary through an [Envoy ingress](../envoy/README.md#gateways),
which ends their TLS, and log in with an access token from the
[identity provider](../authelia/README.md). A group's role gets the group's
members in: `pg_oauth_validator` checks the token's signature, issuer,
audience and type, and lets its `groups` choose the role.

```nix
# nix/role/shop-db/nixos-module.nix, in the shop-db service
idr.postgresql = {
  oauth.enable = true;
  settings = {
    "pg_oauth_validator.audiences" = "postgres";
    "pg_oauth_validator.role_claim" = "groups";
  };
  roles.analysts.options.LOGIN = true;
  databases.shop.access.analysts = "read";
  gateways.public.hba = [''shop analysts oauth issuer="https://auth.example.com" scope="openid groups" validator=pg_oauth_validator delegate_ident_mapping=1''];
};
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
  # The role declares db.example.com's certificate in its flake-module.nix.
  ingress.certificates = [top.config.idr.secrets."db-${meta.id}".certificate];
};
# The provider's keys, behind the same ingress.
idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
```

The ingress publishes port 5432 and has the listener `postgresql`, where the
database's certificate selects its route:

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
imports = [top.self.nixosConfigurations.db-1.config.system.services."shop-db-${top.self.idr.meta.roles.shop-db.id}".idr.envoy.gateways.public.module];
idr.network.links.physical.publish.postgresql = {proto = "tcp"; port = 5432; sources = top.idr-lib.allNetworks;};
idr.envoy.resources.listeners = let
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
in [{
  name = "postgresql";
  address.socket_address = {address = "::"; port_value = 5432; ipv4_compat = true;};
  listener_filters = [{
    name = "envoy.filters.listener.tls_inspector";
    typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
  }];
  filter_chain_matcher.matcher_tree = {
    input = {
      name = "server-name";
      typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
    };
    custom_match = {
      name = "domains";
      typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
    };
  };
}];
```

The ingress also lets the database reach its HTTPS port, for the provider's
keys:

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.shop-db.shopDbId}.inbound.https = {proto = "tcp"; port = 443;};
```

Authelia's client for PostgreSQL is public, logs in with the device flow and
issues JWT access tokens for the audience `postgres`, with the groups:

```nix
# nix/role/auth/nixos-module.nix, in idr.authelia.settings.identity_providers.oidc
clients = [{
  client_id = "postgres";
  client_name = "PostgreSQL";
  public = true;
  grant_types = ["urn:ietf:params:oauth:grant-type:device_code"];
  scopes = ["openid" "groups"];
  audience = ["postgres"];
  requested_audience_mode = "implicit";
  access_token_signed_response_alg = "RS256";
  claims_policy = "postgres";
}];
claims_policies.postgres.access_token = ["groups"];
```

psql 18 logs in with the device flow:

```console
$ psql "host=db.example.com dbname=shop user=analysts sslmode=verify-full sslrootcert=system sslnegotiation=direct oauth_issuer=https://auth.example.com oauth_client_id=postgres"
Visit https://auth.example.com/consent/openid/device-authorization and enter the code: BWWMLPXW
```

Each connection asks for a new confirmation: libpq keeps no token. On
NixOS, start psql with `LD_LIBRARY_PATH=$(nix build --no-link --print-out-paths
nixpkgs#postgresql_18.lib)/lib`, where libpq finds its device flow.
`system_user` names the person, as `oauth:<subject>`.

### Backups

```nix
# nix/role/shop-db/nixos-module.nix, in the shop-db service
imports = [
  top.inputs.idr.modules.service.postgresql
  top.inputs.idr.modules.service.envoy-gateways
];
idr.envoy.gateways.outbound = let
  bucket = "example-backups.s3.eu-central-1.amazonaws.com";
  s3 = "${meta.shopDbId}-s3";
in {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress-psk.enc.json; key = "psk";};
  egress = {
    domains = [bucket];
    listeners = ["s3"];
    envoy.resources = {
      listeners = [{
        name = "s3";
        filter_chains = [{
          name = s3;
          filters = [{
            name = "envoy.filters.network.tcp_proxy";
            typed_config = {
              "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
              stat_prefix = s3;
              cluster = s3;
            };
          }];
        }];
      }];
      clusters = [{
        name = s3;
        type = "LOGICAL_DNS";
        load_assignment = {
          cluster_name = s3;
          endpoints = [{lb_endpoints = [{endpoint.address.socket_address = {address = bucket; port_value = 443;};}];}];
        };
      }];
    };
  };
};
idr.postgresql.pgbackrest = {
  enable = true;
  settings.global = {
    repo1-type = "s3";
    repo1-path = "/shop-db";
    repo1-s3-bucket = "example-backups";
    repo1-s3-endpoint = "s3.eu-central-1.amazonaws.com";
    repo1-s3-region = "eu-central-1";
    repo1-s3-key = "AKIAIOSFODNN7EXAMPLE";
    repo1-s3-key-secret = {sopsFile = ./backup.enc.json; key = "secret";};
    repo1-cipher-type = "aes-256-cbc";
    repo1-cipher-pass = {sopsFile = ./backup.enc.json; key = "cipher"; generate.random = {}; rotate = null;};
    repo1-retention-full = 4;
  };
};
```

The members reach the bucket through an
[egress](../envoy/README.md#gateways), which passes pgBackRest's HTTPS
connections on as they are: pgBackRest checks the bucket's own certificate.
`domains` lists the name that pgBackRest connects to, `<bucket>.<endpoint>`,
or the endpoint alone with `repo1-s3-uri-style = "path"`. The egress role
defines the listener and lets the egress connect to S3:

```nix
# nix/role/egress/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services."egress-${meta.id}" = {
  imports = [
    top.inputs.idr.modules.service.envoy
    top.self.nixosConfigurations.db-1.config.system.services."shop-db-${top.self.idr.meta.roles.shop-db.id}".idr.envoy.gateways.outbound.module
  ];
  idr.mesh.id = meta.egressId;
  idr.network = {
    dns.upstream = "physical";
    links.physical.routes = top.idr-lib.uplinkRoutes {https = {proto = "tcp"; port = 443;};};
  };
  idr.envoy.resources.listeners = [{
    name = "s3";
    address.socket_address = {address = "::"; port_value = 443;};
  }];
};
```

The primary archives WAL continuously. It takes a full backup weekly and a
differential one daily, as `pgbackrest.every` says, in each repository,
counted from the latest backups there, so that after a failover the new
primary continues. Each backup expires older ones by the `retention`
settings.

To restore to a point in time, choose Patroni's `pgbackrest` bootstrap
method. Its keys are options of `pgbackrest restore`:

```nix
# nix/role/shop-db/nixos-module.nix, in the shop-db service
idr.postgresql.patroni.settings.bootstrap = {
  method = "pgbackrest";
  pgbackrest = {
    type = "time";
    target = "2027-03-01 12:00:00+00";
    target-action = "promote";
  };
};
```

Deploy, then make the cluster start anew, with the database's mesh ID as
`<id>`:

```console
# systemctl stop shop-db-<role-id>           # on every member
# idr-postgresql shop-db-<role-id> patronictl remove <id>
# mv /p1/shop-db-<role-id>/data/pgdata /p1/shop-db-<role-id>/pgdata-before-restore   # on every member
# systemctl start shop-db-<role-id>          # on every member
```

The first member restores; the others copy it. Remove the method in the next
deployment. To create a new cluster from another cluster's backups, add
`stanza = "<its mesh ID>"` to the method, and give the new cluster the
repository that holds that stanza.

IDR's [ZFS snapshots](../backup/README.md) of the dataset are crash-consistent
copies too, without point-in-time recovery.

### Operations

`idr-postgresql <service> [program] [arguments]` runs a program as the
service's user in the member's network, with its configuration: `psql` as
`postgres` by default, `patronictl`, `pgbackrest` and the package's programs.
It works while the member is stopped too.

```console
# idr-postgresql shop-db-<role-id> patronictl list
# idr-postgresql shop-db-<role-id> patronictl switchover --candidate <member-name-from-list>
# idr-postgresql shop-db-<role-id> -c 'SELECT * FROM pg_stat_replication'
# idr-postgresql shop-db-<role-id> pgbackrest info
```

Enable the [PostgreSQL exporter](https://github.com/prometheus-community/postgres_exporter)
on all members in the database role, or on a standalone service. Enabling
or disabling it restarts the members by turns to change the set of local
sockets. The exporter connects through peer authentication as a dedicated
`pg_monitor` role with `CONNECT` on `postgres` and serves metrics on loopback.
If you set `unix_socket_permissions`, keep the socket writable by the
exporter's separate user. Each server sharing a namespace needs its own
exporter port. Metrics omit query text.
With [monitoring](../../docs/monitoring.md), the `exporter` endpoint
includes alerts for connection pressure, deadlocks and slow or failed
scrapes.

The [telemetry collector](../telemetry/README.md) scrapes Patroni's
`/metrics` every ten seconds through the local gateway. The apply and
backup loops write their own metrics to `metrics.prom` and `backup.prom`
in the member's state directory. All use the member's source, for
example `source="shop-db-<role-id>"`.

With [deployment-managed Mimir rules](../mimir/README.md#rules-and-alerts),
the `idr-postgresql` group reports failures applying settings, roles or
databases. If `idr_postgresql_apply_failing` stays at 1, check
`journalctl -u shop-db-<role-id>-apply`.

On the mesh, the group also reports a cluster without exactly one
primary and replicas that stay more than 256 MiB behind. Exactly one
member should report `patroni_primary == 1`. Check the election with
`idr-postgresql shop-db-<role-id> patronictl list`.

The `idr-postgresql-patroni` group reports `IdrPostgresqlRestartPending`
when a member has waited a day for a restart to apply changed settings.
Use the same command to find the pending members and restart them one
at a time.

With pgBackRest enabled, the [default alerts](../telemetry/README.md#alerts)
in `idr-postgresql-backup` follow the primary that Patroni reports. They
also cover standalone databases. Each names the machine and service.
IDR sets the source label `idr_pgbackrest` to `patroni` or `standalone`.

| Alert | Condition | Where to check |
|---|---|---|
| `IdrPostgresqlArchiveFailing` | WAL archiving reports failure for ten minutes | `journalctl -u shop-db-<role-id>` |
| `IdrPostgresqlBackupFailing` | The backup loop reports failure for 15 minutes | `journalctl -u shop-db-<role-id>-backup` |
| `IdrPostgresqlBackupReportMissing` | The WAL or backup report stays missing or stale for an hour | `systemctl status shop-db-<role-id>-apply shop-db-<role-id>-backup` |
| `IdrPostgresqlBackupOverdue` | A repository exceeds its schedule and grace period for ten minutes | `idr-postgresql shop-db-<role-id> pgbackrest info` |

Reports go stale after 15 minutes. A backup in progress keeps its report
current for up to a day. Only completed backups count towards a schedule.

The overdue alert allows one extra interval, capped at a day. With the
defaults, a repository needs a full backup in the last eight days and a
full or differential backup in the last two days. Any backup counts
towards the incremental schedule. A schedule set to `null` has no deadline.
When several schedules are overdue in one repository, the alert names
the first in the order `full`, `diff`, `incr`.

Minor versions, Patroni and pgBackRest arrive with nixpkgs and restart the
members by turns.

### Major upgrade

`pg_upgrade` moves the leader's data to the new major in place, and the
replicas copy the leader again. The cluster takes no connections from the
stop of the leader until it starts on the new data; with `--link`,
`pg_upgrade` takes seconds to minutes, by the number of tables rather than
their size.

Note the leader, then stop the replicas and the leader last:

```console
# idr-postgresql shop-db-<role-id> patronictl list
# systemctl stop shop-db-<role-id>
```

Set `package` to the new major with the same extensions, as
`pkgs.postgresql_19.withPackages (ps: [ps.pgvector])`, and deploy it to the
members with [`--boot`](../../docs/deployment.md): the members stay stopped,
since a member does not start on data of another major. On the leader's
machine, `upgrade` moves the data to the major that the machine boots next,
with the cluster's `initdb` options and `pg_upgrade --link`, and removes the
old cluster from etcd. If `initdb` or `pg_upgrade` fails, the command puts
the old data back in place.

```console
# idr-postgresql shop-db-<role-id> upgrade
```

Deploy the leader's machine again: the member starts on the new data and
leads. With pgBackRest enabled, it upgrades the stanza and takes a new full
backup in each repository. Restart the member if a PostgreSQL default has
changed, update the extensions if
`pg_upgrade` wrote `update_extensions.sql`, and collect the statistics that
it does not keep:

```console
# idr-postgresql shop-db-<role-id> patronictl restart <id> --pending
# idr-postgresql shop-db-<role-id> -f update_extensions.sql
# idr-postgresql shop-db-<role-id> vacuumdb --all --analyze-in-stages --missing-stats-only
```

Once it leads, and not before, since a member without data creates a cluster
where etcd knows none, remove the data on each replica's machine and deploy
it again; the member copies the leader:

```console
# idr-postgresql shop-db-<role-id> rm -r pgdata
```

When `patronictl list` shows the replicas streaming, remove `pgdata-18` in
the same way on the leader's machine.
