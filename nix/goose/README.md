## Goose

Each [Goose](https://github.com/pressly/goose) service applies SQL migrations
to one existing database. Run it as a standalone one-shot service or as a
sub-service of an application.

### Configure a migration service

Set `driver` and `dbString` for your database. For password authentication,
include the user name in the URL or MySQL connection string. Supply
`password` as a [runtime secret](../secrets/README.md#secrets-in-module-options).

The migrator connects to SQL Server on a mesh peer. The peer imports the
migrator’s [mesh peer module](../mesh/README.md), allows TCP port 1433 and presents a [trusted certificate](../mesh/README.md#trusted-certificates)
for `sql.example.com`. Run this migrator on one machine because the
`mssql` driver has no migration lock. The roles declare their services' mesh
IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/shop/flake-module.nix
idr.meta.roles.shop.migrateShopId = "ffffffffffff";

# nix/role/sql/flake-module.nix
idr.meta.roles.sql.sqlId = "eeeeeeeeeeee";
```

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
  shop = top.self.packages.${pkgs.stdenv.hostPlatform.system}.shop;
  migrate = {
    imports = [top.inputs.idr.modules.service.goose];
    idr.goose = {
      driver = "mssql";
      dbString = "sqlserver://shop_migrate@sql.example.com:1433?database=shop&encrypt=true";
      password = {sopsFile = ./migrate.enc.json; key = "password";};
      migrationsDirs = ["${shop}/share/db/migrations"];
      migrationsTable = "shop_migrations";
    };
    idr.mesh = {
      id = meta.migrateShopId;
      peers.${top.self.idr.meta.roles.sql.sqlId} = {
        psk = {sopsFile = ./sql-peer.enc.json; key = "psk"; generate.wireguard.psk = true;};
        names = ["sql.example.com"];
      };
    };
  };
in {
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop";
  config = lib.mkIf cfg.enable {
    system.services."migrate-shop-${meta.id}" = migrate;
  };
}
```

### Use an IDR database client

IDR's [PostgreSQL client](../postgresql/README.md#a-database-for-an-application)
supplies the mesh ID and a passwordless connection. Goose uses the default
`postgres` driver. It connects to the primary through Envoy and bypasses
PgBouncer. Replace `migrate` in the `let` above with these two definitions.

```nix
  db = top.self.nixosConfigurations.db-1.config.system.services."shop-db-${top.self.idr.meta.roles.shop-db.id}".idr.postgresql;
  migrate = {
    imports = [
      top.inputs.idr.modules.service.goose
      db.clients.shop_migrate.module
    ];
    idr.goose = {
      migrationsDirs = ["${shop}/share/db/migrations"];
      migrationsTable = "shop_migrations";
    };
  };
```

Keep `clients.shop` from the PostgreSQL example for the application.
Add a client for Goose in the database role. Make it the owner when you
create the database.

```nix
# nix/role/shop-db/nixos-module.nix, in the shop-db service
idr.postgresql = {
  clients.shop_migrate = {
    meshId = top.self.idr.meta.roles.shop.migrateShopId;
    psk = {sopsFile = ./migrate.enc.json; key = "psk"; generate.wireguard.psk = true;};
    database = "shop";
  };
  databases.shop.owner = "shop_migrate";
};
```

[YugabyteDB's YSQL client](../yugabytedb/README.md#applications) works
the same way. Use the service's `idr.yugabytedb` for `db`. Set
`ysql.databases.shop.owner` to `"shop_migrate"`.

### Use MariaDB

Give Goose a separate login in the [MariaDB role](../mariadb/README.md#database-role).
Grant `CREATE`, `SELECT`, `INSERT` and `UPDATE` for the history and lock
tables, plus the privileges the migrations need.

```nix
# In the orders service
idr.mariadb.clients.shop_migrate = {
  meshId = top.self.idr.meta.roles.shop.migrateShopId;
  psk = {sopsFile = ./migrate.enc.json; key = "psk"; generate.wireguard.psk = true;};
  password = {sopsFile = ./migrate.enc.json; key = "password"; generate.password = {};};
  rotation.names = ["shop_migrate" "shop_migrate_b" "shop_migrate_c"];
  databases.orders.privileges = ["CREATE" "SELECT" "INSERT" "UPDATE" "ALTER"];
};
```

If an existing login needs a new privilege such as `ALTER`, deploy the
grant first. Verify it with `SHOW GRANTS` in a fresh session as the
migrator on each member. Then deploy the migration. Goose can connect
before the grant takes effect and stops if the migration fails.

Use this `migrate` in the shop role. Goose selects the `mysql` driver,
connects to the client's host and port and reads the active login's
password at startup. [Promoting a login](../mariadb/README.md#rotate-a-login)
restarts Goose. Omit `database` when the client has just one database.

```nix
  db = top.self.nixosConfigurations.db1.config.system.services."orders-${top.self.idr.meta.roles.orders.id}".idr.mariadb;
  migrate = {
    imports = [
      top.inputs.idr.modules.service.goose
      db.clients.shop_migrate.module
    ];
    idr.goose = {
      database = "orders";
      migrationsDirs = ["${shop}/share/db/migrations"];
    };
  };
```

On Galera, Goose sets [`wsrep_sync_wait=1`](../mariadb/README.md#applications)
so a new connection sees the migration history after failover. To override
the imported connection, set `driver`, `dbString` and any `password` yourself.
Include `wsrep_sync_wait=1` in a custom Galera connection string.

### Write SQL migrations

From the shop's source directory, create one file per change with the
project's `pkgs.goose`.

```console
$ mkdir -p db/migrations
$ goose -dir db/migrations create create_orders sql
```

Grant the shop the privileges it needs in each migration. For example,
`db/migrations/20261220090100_create_orders.sql` grants access to `orders`.

```sql
-- +goose Up
CREATE TABLE orders (id bigint PRIMARY KEY, status text NOT NULL);
GRANT SELECT, INSERT, UPDATE ON orders TO shop;

-- +goose Down
DROP TABLE orders;
```

Install the SQL files in `$out/share/db/migrations` when you build the shop.

Goose applies pending migrations in version order. All directories in
`migrationsDirs` share one history. Give each migration a unique version.
Use a separate `migrationsTable` for each independent history in one
database. Set `allowMissing = true` to apply an older migration that arrives
late.

With `-- +goose NO TRANSACTION`, make the migration safe to repeat after
a partial failure. Do the same if the database commits schema changes
separately, as [MariaDB](https://mariadb.com/docs/server/reference/sql-statements/transactions/sql-statements-that-cause-an-implicit-commit)
and YugabyteDB do by default.

### Start an application after migrations

To run Goose as a sub-service in the PostgreSQL example, replace
`system.services."migrate-shop-${meta.id}" = migrate;` with this definition.

```nix
system.services."shop-${meta.id}" = {config, ...}: let
  migration = "${config.services.migrate.systemd.unitName}.service";
  checkMigration = config.services.migrate.idr.goose.check;
in {
  imports = [db.clients.shop.module];
  services.migrate = migrate;
  idr.mesh.rolling.enable = true;
  systemd.service = {
    after = [migration];
    serviceConfig.ExecCondition = lib.escapeShellArgs checkMigration;
  };
  process.argv = [(lib.getExe shop)];
};
```

At boot, `after` puts Goose first. `ExecCondition` lets the shop start
only after the local migration succeeds. A `requires` dependency would
stop the shop whenever a deployment stops Goose.

While the database is away, Goose keeps trying and the shop waits for it:
both start by themselves once the database is back, without a new
deployment. A migration that itself fails stays failed. Correct it and
deploy again. On PostgreSQL and YSQL, Goose repeats a migration that a
conflict or a lost session interrupted, so on YSQL, which commits schema
changes at once, write migrations that are safe to repeat. An interrupted
`NO TRANSACTION` migration, or one of another driver, stays failed too:
check what it applied, make the file safe to repeat, and deploy again. The
same holds after Goose was killed, as by the OOM killer.

The example packages the SQL files with the shop. A change to any SQL
file gives the shop executable a new Nix store path. This triggers a
[rolling restart](../mesh/README.md#health-checks-and-rolling-restarts).
A replica can stop before Goose starts and remain offline throughout the
migration. Include that time in `admissionTimeoutSeconds` for the other
replicas.

To deploy SQL while the shop continues to run, set
`migrationsDirs = [./db/migrations];`. Exclude that directory from the shop
package's inputs. A change to those files then restarts only Goose.

If several replicas share a machine, use background restarts. The
deployment can then start Goose while replicas wait for their turn.
`restartCheck` keeps the old process running until the local migration
succeeds.

```nix
# In the shop service above, replace idr.mesh.rolling.enable
idr.mesh.rolling = {
  enable = true;
  wait = 0;
  restartCheck = checkMigration;
};
```

For several databases, declare one migration service per database.
List the units in `after`. Give `ExecCondition` the `idr.goose.check` of
each migration, one command per unit. For background restarts, use a
`restartCheck` script that runs each of them.

### Deployment

Goose runs at boot and when its migration inputs change. Include
`connectTimeoutSeconds` and the migration time in the machine's
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts).

PostgreSQL and YSQL use a session lock. If you supply `dbString`, connect
directly or through a session pool. MySQL and MariaDB share one lock
in `goose_lock` per database, even across different history tables.

With locking, several migrators can start together. Each checks for
pending migrations after it acquires the lock. Set
`migrationLockTimeoutSeconds` above the longest expected migration.
On Galera, run one migrator for the cluster. The lock lease can expire
while a [schema change blocks writes](https://mariadb.com/docs/galera-cluster/galera-management/general-operations/performing-schema-upgrades-in-galera-cluster)
on all members.
With other drivers or with `migrationLock = false`, run one migrator at a
time per database.

The migrator reads a new `password` at its next start. If a secret supplies
the entire `dbString`, a change to that secret restarts the migrator.

If Goose fails, the deployment fails. A replica that stopped for the
deployment stays down until the migration succeeds. Check the migration
unit's journal. After you correct the problem, deploy again.

A machine rollback leaves applied migrations in place. Keep the schema
compatible with both releases during deployment and through the rollback
window. Remove obsolete columns in a later release.

The journal reports connection attempts, applied files and their timings.
With [log alerts](../telemetry/README.md#alerts), `GooseMigrationCost`
flags slow runs and high CPU or memory use by the migrator.
